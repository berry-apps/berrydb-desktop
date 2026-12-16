import Foundation

/// Answers every request to `origin` with a 302 to `target`, the way a
/// server's redirect reaches URLSession: through `wasRedirectedTo`, which
/// asks the task's delegate whether to follow. Requests to `target` are
/// counted and answered 200. Each test uses its own host names, so tests
/// running in parallel never share a counter.
public final class RedirectingStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    // Protected by `lock`.
    nonisolated(unsafe) private static var routes: [String: URL] = [:]
    nonisolated(unsafe) private static var hits: [String: [URLRequest]] = [:]

    public static func session(redirecting origin: String, to target: URL) -> URLSession {
        lock.lock(); defer { lock.unlock() }
        routes[origin] = target
        hits[target.host!] = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RedirectingStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    public static func requests(to host: String) -> [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return hits[host] ?? []
    }

    override public class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        lock.lock(); defer { lock.unlock() }
        return routes[host] != nil || hits[host] != nil
    }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override public func startLoading() {
        let url = request.url!
        Self.lock.lock()
        let target = Self.routes[url.host!]
        if target == nil { Self.hits[url.host!, default: []].append(request) }
        Self.lock.unlock()

        if let target {
            let response = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString]
            )!
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override public func stopLoading() {}
}
