import Foundation
import Security

/// Root certificates the macOS keychain trusts for TLS, written as a PEM file
/// that libpq can load through sslrootcert and the mysql client through
/// --ssl-ca.
///
/// The database drivers verify servers against the keychain through the
/// Security framework (swift-nio-ssl 2.37.2). libpq links OpenSSL instead,
/// and sslrootcert=system calls SSL_CTX_set_default_verify_paths
/// (src/interfaces/libpq/fe-secure-openssl.c in PostgreSQL 19.0), which
/// reads CAs from the OPENSSLDIR compiled into libcrypto. scripts/make_app.sh
/// embeds an unmodified copy of a Homebrew libcrypto, the one FreeTDS's
/// libsybdb links, which scripts/build-pg-tools.sh also builds libpq
/// against unless OPENSSL_PREFIX overrides it. Its OPENSSLDIR is therefore
/// whatever that OpenSSL was configured with on the build machine: a
/// Homebrew keg points it at an etc directory under the Homebrew prefix, as
/// the keg's `openssl version -d` prints. Another Mac need not have that
/// directory, and it never holds a CA the user added to the keychain.
///
/// The file carries the root certificates that the user, admin and system
/// trust settings accept for every TLS connection at the time it is
/// written, with denies applied. It does not carry anything else the
/// Security framework applies when it evaluates a chain: OpenSSL accepts
/// any chain to a listed root that passes its own checks. Apple's
/// Certificate Transparency requirement
/// (https://support.apple.com/en-us/103214) and the rule that certificates
/// issued after a cut-off date under some system roots no longer validate
/// (https://support.apple.com/en-us/121668) are not enforced, and trust
/// settings limited to one application, host name or key usage are left
/// out rather than carried over. psql and pg_restore can therefore accept
/// a server certificate the driver rejects. A SecTrust check of the
/// server's chain before launching the tool is not done: it would need a
/// separate connection, whose handshake is not the one psql verifies, and
/// it could not be tested without real trust settings.
public enum KeychainTrustRoots {
    public enum ExportError: Error, LocalizedError {
        case noTrustedRoots

        public var errorDescription: String? {
            "No trusted root certificates could be read from the keychain, so the server certificate cannot be verified. Set a CA certificate file in the connection's TLS settings."
        }
    }

    /// The policy one trust settings entry is limited to.
    enum Policy: Equatable {
        /// No policy constraint: the entry applies to every use.
        case any
        case ssl
        case other
    }

    /// One usage-constraints dictionary of a certificate's trust settings.
    struct SettingsEntry: Equatable {
        let policy: Policy
        /// Limited to one application, host name or key usage, so it does not
        /// hold for every TLS connection libpq makes.
        let isConditional: Bool
        let result: SecTrustSettingsResult
    }

    enum Decision: Equatable {
        case trusted
        case denied
        case unspecified
    }

    /// Decision of one domain's trust settings for TLS server verification.
    /// Rules from SecTrustSettings.h in the macOS SDK: an empty array means
    /// "always trust this cert", a missing result defaults to TrustRoot, and
    /// the array holds if any entry matches the usage. A deny that applies to
    /// TLS in any form rejects the certificate, and only an unconditional
    /// trust accepts it, so the exported set is never wider than what the
    /// keychain trusts for every TLS connection.
    ///
    /// TrustAsRoot counts as no trust. SecTrustSettings.h allows it only on
    /// non-root (not self-signed) certificates, and OpenSSL uses a
    /// non-self-signed certificate from the CA file as an anchor only with
    /// X509_V_FLAG_PARTIAL_CHAIN (X509_VERIFY_PARAM_set_flags(3)), which
    /// libpq never sets: src/interfaces/libpq/fe-secure-openssl.c in
    /// PostgreSQL 19.0 has no reference to it. psql and pg_restore would
    /// therefore still reject a server whose chain ends at such a
    /// certificate.
    static func decision(for entries: [SettingsEntry]) -> Decision {
        if entries.isEmpty { return .trusted }
        let tls = entries.filter { $0.policy != .other }
        if tls.contains(where: { $0.result == .deny }) { return .denied }
        let trusts = tls.contains { !$0.isConditional && $0.result == .trustRoot }
        return trusts ? .trusted : .unspecified
    }

    /// Per-user settings override admin settings, which override the
    /// system's (SecTrustSettings.h). nil means the domain has no settings
    /// for the certificate. A system anchor with no settings anywhere is
    /// trusted; any other certificate needs an explicit trust.
    static func isTrustedForSSL(
        isSystemAnchor: Bool,
        user: [SettingsEntry]?,
        admin: [SettingsEntry]?,
        system: [SettingsEntry]?
    ) -> Bool {
        for entries in [user, admin, system] {
            guard let entries else { continue }
            switch decision(for: entries) {
            case .trusted: return true
            case .denied: return false
            case .unspecified: continue
            }
        }
        return isSystemAnchor
    }

    /// Writes the trusted roots to a new file in `directory`, readable by
    /// its owner only, and returns its URL. The caller removes the file once
    /// the tool that reads it has exited.
    public static func writePEMFile(in directory: URL) throws -> URL {
        try writePEMFile(in: directory, certificates: trustedCertificates())
    }

    static func writePEMFile(in directory: URL, certificates: [Data]) throws -> URL {
        guard !certificates.isEmpty else { throw ExportError.noTrustedRoots }
        let pem = certificates.map(pemBlock).joined()
        let url = directory.appendingPathComponent("berrydb-trust-roots-\(UUID().uuidString).pem")
        guard FileManager.default.createFile(
            atPath: url.path,
            contents: Data(pem.utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return url
    }

    /// A certificate the export considers, as DER bytes.
    struct Candidate: Equatable {
        let der: Data
        /// One of the roots SecTrustCopyAnchorCertificates returns.
        let isSystemAnchor: Bool
    }

    /// What SecTrustSettingsCopyTrustSettings returned for one certificate
    /// in one domain.
    struct DomainLookup {
        let status: OSStatus
        let settings: CFArray?
    }

    private static func trustedCertificates() -> [Data] {
        var anchors: CFArray?
        let systemAnchors = SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess
            ? (anchors as? [SecCertificate]) ?? []
            : []
        var found = systemAnchors.map { ($0, true) }
        for domain in [SecTrustSettingsDomain.admin, .user] {
            var certificates: CFArray?
            if SecTrustSettingsCopyCertificates(domain, &certificates) == errSecSuccess {
                found += ((certificates as? [SecCertificate]) ?? []).map { ($0, false) }
            }
        }

        var byDER: [Data: SecCertificate] = [:]
        let candidates = found.map { certificate, isSystemAnchor in
            let der = SecCertificateCopyData(certificate) as Data
            if byDER[der] == nil { byDER[der] = certificate }
            return Candidate(der: der, isSystemAnchor: isSystemAnchor)
        }
        return trustedRoots(candidates) { der, domain in
            guard let certificate = byDER[der] else { return DomainLookup(status: errSecParam, settings: nil) }
            var raw: CFArray?
            let status = SecTrustSettingsCopyTrustSettings(certificate, domain, &raw)
            return DomainLookup(status: status, settings: raw)
        }
    }

    /// The candidates whose trust settings accept them for TLS, in order.
    /// System anchors come first, so a keychain copy of a system root is
    /// skipped and the root keeps its anchor default.
    static func trustedRoots(
        _ candidates: [Candidate],
        lookup: (Data, SecTrustSettingsDomain) -> DomainLookup
    ) -> [Data] {
        var seen = Set<Data>()
        var trusted: [Data] = []
        for candidate in candidates {
            guard seen.insert(candidate.der).inserted else { continue }
            if isTrustedForSSL(
                isSystemAnchor: candidate.isSystemAnchor,
                user: settings(from: lookup(candidate.der, .user)),
                admin: settings(from: lookup(candidate.der, .admin)),
                system: settings(from: lookup(candidate.der, .system))
            ) {
                trusted.append(candidate.der)
            }
        }
        return trusted
    }

    /// nil only for errSecItemNotFound, the status SecTrustSettings.h
    /// documents for "no Trust settings exist for the cert". A domain with no
    /// settings at all returns it too: tsCopyTrustSettings in
    /// OSX/libsecurity_keychain/lib/SecTrustSettings.cpp of
    /// https://github.com/apple-oss-distributions/Security turns
    /// errSecNoTrustSettings into errSecItemNotFound. Any other failure
    /// leaves the domain's settings unknown, and they may hold a deny, so
    /// the certificate is treated as denied.
    static func settings(from lookup: DomainLookup) -> [SettingsEntry]? {
        if lookup.status == errSecItemNotFound { return nil }
        guard lookup.status == errSecSuccess else { return [unreadable] }
        guard let array = lookup.settings as? [Any] else { return [unreadable] }
        return entries(from: array)
    }

    /// Stands in for settings that exist but cannot be read.
    private static let unreadable = SettingsEntry(policy: .any, isConditional: false, result: .deny)

    /// Reads usage-constraints dictionaries. Anything not understood, such
    /// as an unknown result or a policy that is not a SecPolicy, becomes a
    /// deny, so a misread never adds trust.
    static func entries(from raw: [Any]) -> [SettingsEntry] {
        raw.map { element in
            guard let dictionary = element as? [String: Any] else { return unreadable }
            let policy: Policy
            if let value = dictionary[kSecTrustSettingsPolicy as String] {
                guard CFGetTypeID(value as CFTypeRef) == SecPolicyGetTypeID() else { return unreadable }
                let properties = SecPolicyCopyProperties(value as! SecPolicy) as? [String: Any]
                let oid = properties?[kSecPolicyOid as String] as? String
                policy = oid == (kSecPolicyAppleSSL as String) ? .ssl : .other
            } else {
                policy = .any
            }
            let isConditional = [kSecTrustSettingsApplication, kSecTrustSettingsPolicyString, kSecTrustSettingsKeyUsage]
                .contains { dictionary[$0 as String] != nil }
            let result: SecTrustSettingsResult
            if let value = dictionary[kSecTrustSettingsResult as String] {
                guard let number = value as? NSNumber,
                      let known = SecTrustSettingsResult(rawValue: number.uint32Value),
                      [.trustRoot, .trustAsRoot, .deny, .unspecified].contains(known) else { return unreadable }
                result = known
            } else {
                result = .trustRoot
            }
            return SettingsEntry(policy: policy, isConditional: isConditional, result: result)
        }
    }

    private static func pemBlock(_ der: Data) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----\n"
    }
}
