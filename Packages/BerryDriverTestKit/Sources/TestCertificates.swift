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
