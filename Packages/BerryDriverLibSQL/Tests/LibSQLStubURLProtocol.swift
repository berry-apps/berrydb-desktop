import Foundation
import os

final class LibSQLStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)

    private static let chunkSize = 256
    private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])
    private static let loadedBytesByHost = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
    private static let hostsAnsweringConditionProbe = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// - Parameter answersAutocommitConditionProbe: answer the pipeline that
    ///   `LibSQLDriver.connect` sends to learn whether the server accepts the
    ///   `is_autocommit` batch condition as a Hrana 3 server does, without
    ///   calling `handler`. Pass false to script that pipeline in `handler`.
    static func register(host: String, answersAutocommitConditionProbe: Bool = true, handler: @escaping Handler) {
        handlers.withLock { $0[host] = handler }
        loadedBytesByHost.withLock { $0[host] = 0 }
        hostsAnsweringConditionProbe.withLock { hosts in
            if answersAutocommitConditionProbe {
                hosts.insert(host)
            } else {
                hosts.remove(host)
            }
        }
    }

    static func unregister(host: String) {
        handlers.withLock { _ = $0.removeValue(forKey: host) }
        loadedBytesByHost.withLock { _ = $0.removeValue(forKey: host) }
        hostsAnsweringConditionProbe.withLock { _ = $0.remove(host) }
    }

    /// The connect-time probe: one batch step under `is_autocommit`, then
    /// `close`.
    static func isAutocommitConditionProbe(_ body: Data?) -> Bool {
        guard let body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let requests = json["requests"] as? [[String: Any]],
              requests.count == 2,
              requests[1]["type"] as? String == "close",
              let batch = requests[0]["batch"] as? [String: Any],
              let steps = batch["steps"] as? [[String: Any]],
              steps.count == 1,
              let condition = steps[0]["condition"] as? [String: Any]
        else { return false }
        return condition["type"] as? String == "is_autocommit"
    }

    /// What sqld answers to the probe on a fresh stream, where the
    /// connection is in autocommit and the step runs.
    static let autocommitConditionProbeAnswer = Data("""
    {"baton":null,"base_url":null,"results":[\
    {"type":"ok","response":{"type":"batch","result":{"step_results":[\
    {"cols":[],"rows":[],"affected_row_count":0,"last_insert_rowid":null}],"step_errors":[null]}}},\
    {"type":"ok","response":{"type":"close"}}]}
    """.utf8)

    static func resetLoadedBytes(host: String) {
        loadedBytesByHost.withLock { $0[host] = 0 }
    }

    static func loadedBytes(host: String) -> Int {
        loadedBytesByHost.withLock { $0[host] ?? 0 }
    }

    static func sessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LibSQLStubURLProtocol.self]
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handlers.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        let currentRequest = request
        let body = Self.readBody(from: currentRequest)
        let answersProbe = Self.hostsAnsweringConditionProbe.withLock { $0.contains(host) }
            && Self.isAutocommitConditionProbe(body)
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            if answersProbe, let url = currentRequest.url,
               let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil) {
                guard !self.cancelled.withLock({ $0 }) else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: Self.autocommitConditionProbeAnswer)
                self.client?.urlProtocolDidFinishLoading(self)
                return
            }
            do {
                let (response, data) = try handler(currentRequest, body)
                guard !self.cancelled.withLock({ $0 }) else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty {
                    var offset = 0
                    while offset < data.count {
                        guard !self.cancelled.withLock({ $0 }) else { return }
                        let end = min(offset + Self.chunkSize, data.count)
                        let chunk = data.subdata(in: offset..<end)
                        self.client?.urlProtocol(self, didLoad: chunk)
                        Self.loadedBytesByHost.withLock { counts in
                            counts[host, default: 0] += chunk.count
                        }
                        offset = end
                        if offset < data.count {
                            Thread.sleep(forTimeInterval: 0.002)
                        }
                    }
                }
                guard !self.cancelled.withLock({ $0 }) else { return }
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !self.cancelled.withLock({ $0 }) else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        cancelled.withLock { $0 = true }
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }
}

/// A request that a test cancels while it is under way. The stub reports that
/// the request has begun and leaves it unanswered, so only the cancel can end
/// the statement.
final class HeldRequest: Sendable {
    private let begun = AsyncStream.makeStream(of: Void.self)
    private let end = DispatchSemaphore(value: 0)

    /// Called by the stub. It holds up a thread of a dispatch queue, for no
    /// more than 150 seconds should the test never release it.
    func hold() {
        begun.continuation.yield()
        _ = end.wait(timeout: .now() + 240)
    }

    /// Returns early when the task that waits is cancelled.
    func waitUntilBegun() async {
        for await _ in begun.stream { return }
    }

    func release() { end.signal() }
}
