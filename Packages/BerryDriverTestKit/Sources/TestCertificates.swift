import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Security

/// A throwaway certificate authority for TLS tests, generated with the
/// system `/usr/bin/openssl` in a directory of its own. Nothing is added to
/// a keychain: tests hand the certificates to SecTrust or a TLS library
/// directly.
public struct TestCertificateAuthority: Sendable {
    public let directory: String
    /// The CA certificate, PEM.
    public let caPath: String

    public init() throws {
        directory = NSTemporaryDirectory() + "berry_ca_\(UUID().uuidString)"
        caPath = directory + "/ca.pem"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try Self.openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=Test CA",
                          "-keyout", directory + "/ca.key", "-out", caPath])
    }

    /// This CA as a server that issued its certificate itself.
    public var asSelfSignedServer: (certPath: String, keyPath: String) { (caPath, directory + "/ca.key") }

    /// `leaf` with the CA certificate behind it, as a server shows both.
    public func withAuthority(_ leaf: (certPath: String, keyPath: String)) throws -> (certPath: String, keyPath: String) {
        let path = leaf.certPath + ".chain"
        let both = try String(contentsOfFile: leaf.certPath, encoding: .utf8) + String(contentsOfFile: caPath, encoding: .utf8)
        try both.write(toFile: path, atomically: true, encoding: .utf8)
        return (path, leaf.keyPath)
    }

    /// The certificates in PEM files, in DER.
    public static func chain(_ paths: String...) throws -> [Data] {
        try paths.map { SecCertificateCopyData(try certificate(pemFile: $0)) as Data }
    }

    /// A server certificate signed by this CA. `subjectAltName` is the
    /// OpenSSL form, for example `DNS:db.example.test` or `IP:127.0.0.1`.
    public func issue(_ name: String, subjectAltName: String) throws -> (certPath: String, keyPath: String) {
        let base = directory + "/" + name
        try Self.openssl(["req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=\(name)",
                          "-keyout", base + ".key", "-out", base + ".csr"])
        try "subjectAltName=\(subjectAltName)\nextendedKeyUsage=serverAuth\n"
            .write(toFile: base + ".ext", atomically: true, encoding: .utf8)
        try Self.openssl(["x509", "-req", "-in", base + ".csr", "-CA", caPath, "-CAkey", directory + "/ca.key",
                          "-CAcreateserial", "-days", "1", "-extfile", base + ".ext", "-out", base + ".pem"])
        return (base + ".pem", base + ".key")
    }

    public func remove() {
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// The trust a TLS handshake with `dialedHost` hands a client for
    /// `leafPath`: the SSL policy for that host and the system anchors.
    public static func serverTrust(leafPath: String, dialedHost: String) throws -> SecTrust {
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(
            [try certificate(pemFile: leafPath)] as CFArray, SecPolicyCreateSSL(true, dialedHost as CFString), &trust
        )
        guard status == errSecSuccess, let trust else { throw TestCertificateError("SecTrust for \(leafPath)") }
        return trust
    }

    public static func certificate(pemFile path: String) throws -> SecCertificate {
        let pem = try String(contentsOfFile: path, encoding: .utf8)
        let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: base64), let certificate = SecCertificateCreateWithData(nil, der as CFData)
        else { throw TestCertificateError("no certificate in \(path)") }
        return certificate
    }

    private static func openssl(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw TestCertificateError("openssl \(arguments.first ?? "") exited with \(process.terminationStatus)")
        }
    }
}

public struct TestCertificateError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// A TLS server presenting one certificate on a free port of 127.0.0.1,
/// for tests that need a real handshake. It accepts connections until
/// `stop()`; with `http` each one gets an HTTP 200 response to its first
/// request and is then closed. It is not `openssl s_server`, because the
/// system LibreSSL 3.3.6 takes only a port for `-accept` (its usage text,
/// `-accept port`), so it cannot be bound to 127.0.0.1.
public final class TestTLSServer: Sendable {
    public let port: Int
    private let channel: Channel

    public init(certPath: String, keyPath: String, http: Bool = false) async throws {
        let context = try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: try NIOSSLCertificate.fromPEMFile(certPath).map { .certificate($0) },
            privateKey: .privateKey(try NIOSSLPrivateKey(file: keyPath, format: .pem))
        ))
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
                    if http { try channel.pipeline.syncOperations.addHandler(HTTPOKResponder()) }
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress?.port ?? 0
    }

    public func stop() {
        channel.close(promise: nil)
    }
}

/// Answers the first request on a connection, once its header has arrived,
/// with an empty 200 response, then closes the connection.
private final class HTTPOKResponder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var received = ByteBuffer()
    private var answered = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        received.writeBuffer(&bytes)
        guard !answered, received.readableBytesView.firstRange(of: Array("\r\n\r\n".utf8)) != nil else { return }
        answered = true
        let response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(channel.allocator.buffer(string: response))).whenComplete { _ in
            channel.close(promise: nil)
        }
    }
}
