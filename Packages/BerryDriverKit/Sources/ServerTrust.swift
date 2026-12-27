import Foundation
import Security

/// The server certificate check of a driver on Apple's TLS stack (URLSession
/// or Network.framework) when the default evaluation does not fit the
/// profile: the default checks the dialed host against the system roots,
/// while the profile may name another host (an SSH tunnel dials 127.0.0.1),
/// skip the name (verify-ca) or trust only its own CA file.
///
/// The CA file replaces the system roots, as `trustRoots = .file(...)` does
/// for the SwiftNIO SSL drivers (Postgres, MySQL, Redis), and only in the
/// modes that verify the certificate; `prefer` and `require` ignore it there
/// too.
public struct ServerTrust: Sendable {
    /// The name the certificate must list; nil in verify-ca, which checks
    /// the chain only.
    public let serverName: String?
    /// DER of every certificate in the profile's CA file, nil for the
    /// system roots.
    let anchors: [Data]?
    /// The certificates the connection is held to; they then decide alone.
    var known: [TrustedCertificate] = []
    var takesAnyCertificate = false

    /// The check for a connection that dials `dialedHost`, or nil when the
    /// default evaluation already is that check. Throws when the CA file
    /// cannot be read or holds no certificate: falling back to the system
    /// roots would trust servers the profile does not. Also throws when a
    /// tunneled config checks a name but has none of the profile's: the
    /// dialed 127.0.0.1 would be checked instead.
    public static func custom(for config: ConnectionConfig, dialedHost: String) throws -> ServerTrust? {
        guard config.tlsMode != .disable else { return nil }
        if !config.trustedCertificates.isEmpty || config.takesAnyCertificate {
            return ServerTrust(
                serverName: config.tlsServerName ?? dialedHost, anchors: nil,
                known: config.trustedCertificates, takesAnyCertificate: config.takesAnyCertificate)
        }
        let caCertPath = config.tlsMode.verifiesCertificate ? config.caCertPath : nil
        guard config.throughSSHTunnel || caCertPath != nil || config.tlsMode == .verifyCA else { return nil }
        if config.throughSSHTunnel && config.tlsMode != .verifyCA && config.tlsServerName == nil {
            throw DriverError.connectionFailed("TLS through an SSH tunnel needs the server's host name")
        }
        return ServerTrust(
            serverName: config.tlsMode == .verifyCA ? nil : (config.tlsServerName ?? dialedHost),
            anchors: try caCertPath.map(Self.certificates(inPEMFile:))
        )
    }

    /// Evaluates `trust` with the SSL policy for `serverName` (none for
    /// verify-ca) and, with a CA file, its certificates as the only anchors
    /// (https://developer.apple.com/documentation/security/sectrustsetanchorcertificatesonly(_:_:)).
    /// An IP address as the name matches only a certificate listing that
    /// address (observed on macOS 27.2 with SecTrust and a certificate for
    /// IP address 10.0.0.5), so a tunnel's 127.0.0.1 plays no part.
    public func evaluate(_ trust: SecTrust) -> Bool {
        if takesAnyCertificate { return true }
        if !known.isEmpty { return known.accepts(trust, host: serverName) }
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString?)) == errSecSuccess else {
            return false
        }
        if let anchors {
            let certificates = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard SecTrustSetAnchorCertificates(trust, certificates as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess
            else { return false }
        }
        return SecTrustEvaluateWithError(trust, nil)
    }

    package static func certificates(inPEMFile path: String) throws -> [Data] {
        guard let pem = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw DriverError.connectionFailed("Could not read the CA certificate file \(path)")
        }
        let blocks = pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst()
        let certificates = blocks.compactMap { block -> Data? in
            guard let body = block.components(separatedBy: "-----END CERTIFICATE-----").first,
                  let der = Data(base64Encoded: body, options: .ignoreUnknownCharacters),
                  SecCertificateCreateWithData(nil, der as CFData) != nil
            else { return nil }
            return der
        }
        guard !certificates.isEmpty else {
            throw DriverError.connectionFailed("The CA certificate file \(path) holds no PEM certificate")
        }
        return certificates
    }
}
