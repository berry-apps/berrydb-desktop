import Foundation
import Security
import Testing

@testable import BerryDriverKit

@Suite("HTTP driver session through an SSH tunnel")
struct HTTPDriverSessionTests {
    private let profile = ConnectionConfig(driver: .elasticsearch, name: "es", host: "search.example.test", port: 9200, tlsMode: .verifyFull)

    @Test("Only a tunneled TLS config gets a trust delegate")
    func delegateOnlyWhenTunneled() throws {
        #expect(TunnelServerTrustDelegate(config: profile) == nil)
        let tunneled = profile.replacingEndpoint(host: "127.0.0.1", port: 6000)
        let delegate = try #require(TunnelServerTrustDelegate(config: tunneled))
        #expect(delegate.serverName == "search.example.test")
        #expect(delegate.tunnelHost == "127.0.0.1")
        #expect(delegate.tunnelPort == 6000)
        let plain = ConnectionConfig(driver: .elasticsearch, name: "es", host: "search.example.test", port: 9200, tlsMode: .disable)
        #expect(TunnelServerTrustDelegate(config: plain.replacingEndpoint(host: "127.0.0.1", port: 6000)) == nil)
        #expect(HTTPDriverSession.make(for: tunneled).delegate is TunnelServerTrustDelegate)
        #expect(HTTPDriverSession.make(for: profile).delegate == nil)
    }

    @Test("URLSession finds the delegate's server-trust method")
    func witnessesTheObjectiveCRequirement() throws {
        let delegate = try #require(TunnelServerTrustDelegate(config: profile.replacingEndpoint(host: "127.0.0.1", port: 6000)))
        #expect(delegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))))
    }

    @Test("A challenge from anywhere but the tunnel gets the default handling")
    func otherHostsDefault() throws {
        let delegate = try #require(TunnelServerTrustDelegate(config: profile.replacingEndpoint(host: "127.0.0.1", port: 6000)))
        let space = URLProtectionSpace(
            host: "elsewhere.example.test", port: 6000, protocol: "https", realm: nil,
            authenticationMethod: NSURLAuthenticationMethodServerTrust
        )
        let challenge = URLAuthenticationChallenge(
            protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
            failureResponse: nil, error: nil, sender: NoSender()
        )
        let outcome = Outcome()
        delegate.urlSession(URLSession(configuration: .ephemeral), didReceive: challenge) { disposition, _ in
            outcome.disposition = disposition
        }
        #expect(outcome.disposition == .performDefaultHandling)
    }

    @Test("Trust is evaluated for the given name, not the address dialed")
    func evaluatesForName() throws {
        let dir = NSTemporaryDirectory() + "berry_trust_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=Test CA",
                     "-keyout", dir + "/ca.key", "-out", dir + "/ca.pem"])
        try openssl(["req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=leaf",
                     "-keyout", dir + "/leaf.key", "-out", dir + "/leaf.csr"])
        try "subjectAltName=DNS:search.example.test\nextendedKeyUsage=serverAuth\n"
            .write(toFile: dir + "/leaf.ext", atomically: true, encoding: .utf8)
        try openssl(["x509", "-req", "-in", dir + "/leaf.csr", "-CA", dir + "/ca.pem", "-CAkey", dir + "/ca.key",
                     "-CAcreateserial", "-days", "1", "-extfile", dir + "/leaf.ext", "-out", dir + "/leaf.pem"])
        let ca = try certificate(dir + "/ca.pem")
        let leaf = try certificate(dir + "/leaf.pem")

        func trust() throws -> SecTrust {
            var trust: SecTrust?
            SecTrustCreateWithCertificates([leaf] as CFArray, SecPolicyCreateSSL(true, "127.0.0.1" as CFString), &trust)
            let created = try #require(trust)
            SecTrustSetAnchorCertificates(created, [ca] as CFArray)
            return created
        }
        #expect(TunnelServerTrustDelegate.evaluate(try trust(), serverName: "search.example.test"))
        #expect(!TunnelServerTrustDelegate.evaluate(try trust(), serverName: "other.example.test"))
        #expect(!TunnelServerTrustDelegate.evaluate(try trust(), serverName: "127.0.0.1"))
    }

    private func openssl(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func certificate(_ path: String) throws -> SecCertificate {
        let pem = try String(contentsOfFile: path, encoding: .utf8)
        let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        let der = try #require(Data(base64Encoded: base64))
        return try #require(SecCertificateCreateWithData(nil, der as CFData))
    }
}

private final class Outcome: @unchecked Sendable {
    var disposition: URLSession.AuthChallengeDisposition?
}

private final class NoSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}
