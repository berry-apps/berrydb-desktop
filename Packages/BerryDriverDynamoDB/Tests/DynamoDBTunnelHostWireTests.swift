import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverDynamoDB

/// The `Host` URLSession puts on the wire, read from a loopback socket.
/// Apple lists `Host` among the headers URLSession may ignore or overwrite
/// (https://developer.apple.com/documentation/foundation/nsurlrequest#Reserved-HTTP-headers),
/// and the stubbed URLProtocol tests only see the request as the client
/// built it. If URLSession ever dropped the header, the signature would no
/// longer cover the `Host` the server receives, and this test would fail.
@Suite("DynamoDB Host header on the wire through a tunnel")
struct DynamoDBTunnelHostWireTests {
    @Test func theSignedHostIsTheHostOnTheWire() async throws {
        let server = try OneShotHTTPServer()
        let profile = ConnectionConfig(
            driver: .dynamodb, name: "test", host: "db.example.test", port: 8000, tlsMode: .disable,
            awsAccessKeyID: "fakeAccessKeyId", awsSecretAccessKey: "fakeSecretAccessKey", awsRegion: "us-east-1"
        )
        let client = try DynamoDBHTTPClient(config: profile.replacingEndpoint(host: "127.0.0.1", port: server.port))
        _ = try await within { try await client.listTables() }

        let lines = try #require(server.requestHead()).components(separatedBy: "\r\n")
        let hosts = lines.filter { $0.lowercased().hasPrefix("host:") }
        #expect(hosts == ["Host: db.example.test:8000"])
        let authorization = try #require(lines.first { $0.lowercased().hasPrefix("authorization:") })
        #expect(authorization.contains("SignedHeaders=content-type;host;"))
    }
}

/// Accepts one connection on 127.0.0.1, keeps the request head and answers
/// an empty ListTables page.
private final class OneShotHTTPServer: @unchecked Sendable {
    let port: Int
    private let listener: Int32
    private let lock = NSLock()
    private var head: String?
    private let done = DispatchSemaphore(value: 0)

    init() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        // The accepted socket inherits SO_NOSIGPIPE from the listener, even
        // when the client has already reset the connection (observed on
        // macOS 27.3), so the response to a client that gave up fails with
        // EPIPE instead of raising SIGPIPE in the test process.
        var on: Int32 = 1
        guard setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(listener)
            throw POSIXError(.EINVAL)
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(listener, pointer, length) == 0
                    && listen(listener, 1) == 0
                    && getsockname(listener, pointer, &length) == 0
            }
        }
        guard bound else {
            close(listener)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.listener = listener
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in serve() }
    }

    /// The request head, once the one request has been answered.
    func requestHead() -> String? {
        done.wait()
        lock.lock(); defer { lock.unlock() }
        return head
    }

    private func serve() {
        defer {
            close(listener)
            done.signal()
        }
        let connection = accept(listener, nil, nil)
        guard connection >= 0 else { return }
        defer { close(connection) }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while received.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = read(connection, &buffer, buffer.count)
            guard count > 0 else { return }
            received.append(buffer, count: count)
        }
        let separator = received.range(of: Data("\r\n\r\n".utf8))!
        let requestHead = String(decoding: received[..<separator.lowerBound], as: UTF8.self)
        // Reads the body before answering: closing with unread bytes can
        // reset the connection and lose the response.
        let bodyLength = requestHead.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
        while received.count - separator.upperBound < bodyLength {
            let count = read(connection, &buffer, buffer.count)
            guard count > 0 else { return }
            received.append(buffer, count: count)
        }
        lock.lock()
        head = requestHead
        lock.unlock()
        let body = #"{"TableNames":[]}"#
        let response = "HTTP/1.1 200 OK\r\nContent-Type: application/x-amz-json-1.0\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        _ = response.withCString { write(connection, $0, strlen($0)) }
    }
}
