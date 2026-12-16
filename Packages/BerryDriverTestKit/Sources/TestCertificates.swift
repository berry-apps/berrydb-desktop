import Foundation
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

/// `openssl s_server` presenting one certificate on a free port of
/// 127.0.0.1, for tests that need a real TLS handshake. It answers every
/// connection, one after another, until `stop()`; with `http` each one gets
/// an HTTP 200 status page (`-www`).
public final class TestTLSServer: @unchecked Sendable {
    public let port: Int
    private let process: Process

    public init(certPath: String, keyPath: String, http: Bool = false) throws {
        port = try Self.freePort()
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = ["s_server", "-accept", String(port), "-cert", certPath, "-key", keyPath, "-quiet"]
            + (http ? ["-www"] : [])
        process.standardInput = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(5)
        while !Self.accepts(port) {
            guard process.isRunning, Date() < deadline else {
                stop()
                throw TestCertificateError("openssl s_server did not listen on port \(port)")
            }
            usleep(20_000)
        }
    }

    public func stop() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    /// A port the kernel just handed out, released for the server to bind.
    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = loopback(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw TestCertificateError("no free port") }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private static func accepts(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = loopback(port: port)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private static func loopback(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}
