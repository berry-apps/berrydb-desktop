import CryptoKit
import Foundation
import Security

/// What a connection remembers of its server from the first time it was met.
public enum KnownServer: Codable, Hashable, Sendable {
    /// It showed a certificate that holds for its name.
    case verified
    /// It is known by one of these certificates, which nobody else vouches
    /// for. The newest is the last. There are several where more than one
    /// server answers at the address, as the nodes of a cluster do.
    case trusted([TrustedCertificate])
    /// It does not offer TLS.
    case withoutTLS
    /// Encrypted, with whatever certificate. It holds only where no network
    /// lies before the server: `ConnectionConfig.isNearServer`.
    case unchecked
    /// Always encrypted, also over a network, to a server that cannot be
    /// recognised: a person agreed to that. `subject` is the one of the
    /// self-signed certificates that the server makes anew at each start, and
    /// another kind of certificate is asked about. Nil asks about none.
    case encryptedOnly(subject: Data?)

    /// The certificates of `trusted`, none for any other.
    public var certificates: [TrustedCertificate] {
        if case .trusted(let certificates) = self { return certificates }
        return []
    }

    package var isEncryptedOnly: Bool {
        if case .encryptedOnly = self { return true }
        return false
    }
}

/// How a connection in the "Automatic" setting stands to its server.
public enum ServerRecognition: Hashable, Sendable {
    /// Never met: no driver signs in.
    case new
    /// Saved before servers were remembered. It connects as its saved mode
    /// says until a person opens it, which is when its server is remembered.
    case earlier
    case known(KnownServer)

    public var known: KnownServer? {
        if case .known(let server) = self { return server }
        return nil
    }
}

/// A certificate that is trusted for one connection.
public struct TrustedCertificate: Codable, Hashable, Sendable {
    /// The server's own certificate, in DER.
    public let certificate: Data
    /// The self-signed certificate that the server showed as its authority
    /// and that did issue `certificate`; the same as `certificate` for one
    /// that is self-signed.
    public let authority: Data?
    /// The name another certificate of the same authority has to carry: the
    /// host of the connection where the certificate is made out to it, else
    /// one that the certificate has. Nil when it has none that can be checked:
    /// a library then goes by the authority alone.
    public let name: String?
    /// An authority that the system knows vouches for `name`.
    let isPublic: Bool
    /// The certificates between it and that authority that the server leaves
    /// out. macOS finds them by itself, OpenSSL does not.
    let missing: [Data]

    public init(
        certificate: Data, authority: Data?, name: String?, isPublic: Bool = false, missing: [Data] = []
    ) {
        (self.certificate, self.authority, self.name) = (certificate, authority, name)
        (self.isPublic, self.missing) = (isPublic, missing)
    }

    public var isSelfSigned: Bool { certificate == authority }

    /// The SHA-256 fingerprint, as `openssl x509 -fingerprint -sha256`
    /// prints it.
    public var fingerprint: String {
        SHA256.hash(data: certificate).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Whom a self-signed certificate is made out to, in a form to compare;
    /// nil for any other.
    package var ownSubject: Data? {
        guard isSelfSigned, let read = SecCertificateCreateWithData(nil, certificate as CFData) else { return nil }
        return SecCertificateCopyNormalizedSubjectSequence(read) as Data?
    }

    // MARK: - The certificate check of a library

    /// What holds a library to a certificate that takes trusted roots and a
    /// name, and no check of the app's own.
    public struct LibraryCheck: Hashable, Sendable {
        /// The roots, besides those of the system where `addsSystemRoots`.
        /// One that is not self-signed is there only besides those: the
        /// certificate check of macOS takes it, while OpenSSL and BoringSSL
        /// need `X509_V_FLAG_PARTIAL_CHAIN` for it.
        public var roots: [Data] = []
        public var addsSystemRoots = false
        /// The name to check, nil where the roots alone say which server it is.
        public var name: String?
        /// `TrustedCertificate.missing`.
        public var intermediates: [Data] = []

        /// Whether `known` passes this one where it passes `own`, which is
        /// its own check.
        func covers(_ own: LibraryCheck, of known: TrustedCertificate) -> Bool {
            let hasName = name == own.name || name.map(known.isMadeOut) ?? true
            return hasName && (addsSystemRoots || !own.addsSystemRoots)
                && own.roots.allSatisfy(roots.contains) && own.intermediates.allSatisfy(intermediates.contains)
        }
    }

    /// Nil when no such check fits: an own authority that the server does not
    /// show, with a certificate that the rules of Apple refuse, and one that
    /// is out of date.
    public var libraryCheck: LibraryCheck? {
        if isPublic { return name.map { LibraryCheck(addsSystemRoots: true, name: $0, intermediates: missing) } }
        let root = authority ?? certificate
        guard let read = SecCertificateCreateWithData(nil, root as CFData), ServerCertificate.isInForce(read) else { return nil }
        if authority != nil { return LibraryCheck(roots: [root], name: isSelfSigned ? nil : name) }
        // Any public certificate would pass without a name.
        guard let name, let trust = ServerCertificate.trust([certificate]),
              ServerTrust(serverName: name, anchors: [certificate]).evaluate(trust)
        else { return nil }
        return LibraryCheck(roots: [certificate], addsSystemRoots: true, name: name)
    }

    /// Whether the driver can hold a server that shows this certificate now
    /// to it.
    /// - Parameter throughSSHTunnel: the drivers on SwiftNIO SSL then check
    ///   names and no addresses (`ConnectionConfig.sniServerName`).
    public func canBeHeld(by driver: DriverID, throughSSHTunnel: Bool) -> Bool {
        guard driver.checksWithALibrary else { return true }
        // A library refuses a certificate that is out of date.
        guard let shown = SecCertificateCreateWithData(nil, certificate as CFData), ServerCertificate.isInForce(shown),
              let check = libraryCheck
        else { return false }
        guard driver != .sqlserver else { return check.isForOpenSSL }
        return !throughSSHTunnel || check.name.map(ConnectionConfig.isIPAddress) != true
    }

    // MARK: - Names

    func isMadeOut(to name: String) -> Bool {
        SecCertificateCreateWithData(nil, certificate as CFData).map { Self.names($0, include: name) } ?? false
    }

    /// Whether `certificate` is made out to `host`: one of its names, with
    /// `*` for the first label (https://www.rfc-editor.org/rfc/rfc6125#section-6.4),
    /// or one of its addresses.
    static func names(_ certificate: SecCertificate, include host: String) -> Bool {
        let host = host.lowercased()
        return ServerCertificate.names(of: certificate).contains { name in
            let name = name.lowercased()
            guard name.hasPrefix("*."), let dot = host.firstIndex(of: ".") else { return name == host }
            return host[dot...] == name.dropFirst()
        }
    }
}

extension TrustedCertificate.LibraryCheck {
    /// OpenSSL takes no root that is not self-signed.
    package var isForOpenSSL: Bool { roots.isEmpty || !addsSystemRoots }
}

extension DriverID {
    /// The certificate check takes roots and one name (`LibraryCheck`). The
    /// other drivers look at each certificate themselves.
    var checksWithALibrary: Bool { self == .mysql || self == .redis || self == .sqlserver }
}

extension [TrustedCertificate] {
    /// How many certificates a connection remembers. The oldest goes first.
    static var limit: Int { 8 }

    /// With `new` as the newest. It takes the place of the one it renews.
    public func adding(_ new: TrustedCertificate) -> [TrustedCertificate] {
        if contains(new) {
            // The order counts only where one check does not fit them all.
            guard let own = new.libraryCheck, libraryCheck?.covers(own, of: new) == false else { return self }
        }
        let kept = filter { old in
            let isRenewal = old.name == new.name && !old.isSelfSigned
                && ((old.isPublic && new.isPublic) || (old.authority != nil && old.authority == new.authority))
            return old.certificate != new.certificate && !isRenewal
        }
        return Array(kept.suffix(Self.limit - 1)) + [new]
    }

    /// Whether a server that shows the chain in `trust` is one of these: it
    /// has the same certificate, one that the system can verify for `host` or
    /// for the name remembered, or another of the same authority with the same
    /// name.
    public func accepts(_ trust: SecTrust, host: String?) -> Bool {
        let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
        guard let shown = chain?.first else { return false }
        let data = SecCertificateCopyData(shown) as Data
        if contains(where: { $0.certificate == data }) { return true }
        // Before any check with roots of its own, which stay with `trust`.
        var publicNames = Set(compactMap { $0.authority == nil ? $0.name : nil })
        if let host { publicNames.insert(host) }
        for name in publicNames where ServerTrust(serverName: name, anchors: nil).evaluate(trust) { return true }
        let isForHost = host.map { TrustedCertificate.names(shown, include: $0) } == true
        return contains { known in
            guard let authority = known.authority, !known.isSelfSigned, let name = known.name else { return false }
            guard isForHost || TrustedCertificate.names(shown, include: name) else { return false }
            return ServerCertificate.isIssued(trust, by: authority)
        }
    }

    /// The same for the certificates as they came from the server.
    public func accepts(chain: [Data], host: String?) -> Bool {
        guard let trust = ServerCertificate.trust(chain) else { return false }
        return accepts(trust, host: host)
    }

    /// One check of a library for all of them, as far as there is one. A
    /// library takes one name at most.
    ///
    /// It is for the newest certificate and those like it. Certificates of the
    /// person's own authorities are checked together by a name that all have.
    /// Where each has another one, as the nodes of a cluster can, the
    /// authorities alone decide (`passesAnyName(on:)`). With a public
    /// authority, or a self-signed certificate that has no name to check, in
    /// the same check, a name that has to count would be lost. Such another
    /// one is found by the check of the server that follows a failed sign-in.
    public var libraryCheck: TrustedCertificate.LibraryCheck? {
        let held = reversed().filter { $0.libraryCheck != nil }
        guard var all = held.first?.libraryCheck else { return nil }
        let alike = held.filter { known in
            guard let own = known.libraryCheck, own.addsSystemRoots == all.addsSystemRoots else { return false }
            return own.name == all.name || (!own.addsSystemRoots && own.name != nil && all.name != nil)
        }
        let checks = alike.compactMap(\.libraryCheck)
        if checks.contains(where: { $0.name != all.name }) { all.name = alike.commonName }
        for check in checks.dropFirst() {
            all.roots += check.roots.filter { !all.roots.contains($0) }
            all.intermediates += check.intermediates.filter { !all.intermediates.contains($0) }
        }
        return all
    }

    /// A name that each of these is made out to.
    private var commonName: String? {
        guard let first, let read = SecCertificateCreateWithData(nil, first.certificate as CFData) else { return nil }
        let names = ServerCertificate.checkable(ServerCertificate.names(of: read))
        return names.first { name in allSatisfy { $0.isMadeOut(to: name) } }
    }

    /// Whether `driver` takes any certificate of their authorities, whatever
    /// its name, although these have names: none is in all of them.
    public func passesAnyName(on driver: DriverID) -> Bool {
        guard driver.checksWithALibrary, count > 1, let check = libraryCheck, check.name == nil else { return false }
        return contains { known in
            guard let own = known.libraryCheck, own.name != nil, !own.addsSystemRoots else { return false }
            return own.roots.allSatisfy(check.roots.contains)
        }
    }
}

/// A certificate as a server showed it, and what there is to say about it.
public struct ServerCertificate: Hashable, Sendable {
    /// Why it does not prove which server this is.
    public enum Problem: Hashable, Sendable {
        case selfSigned
        case unknownAuthority
        /// It is in order, but for these names.
        case otherName([String])
        case outOfDate
    }

    /// Nil for a certificate that holds for the host.
    public let problem: Problem?
    public let trusted: TrustedCertificate
    /// The common name, for the person to read.
    public let summary: String?
    /// The certificates as they came, in DER.
    let chain: [Data]

    /// Nil for a chain without a readable certificate.
    package init?(chain: [Data], host: String) {
        guard let trust = Self.trust(chain), let data = chain.first,
              let shown = SecCertificateCreateWithData(nil, data as CFData)
        else { return nil }
        self.chain = chain
        summary = SecCertificateCopySubjectSummary(shown) as String?
        let names = Self.names(of: shown)
        let isForHost = TrustedCertificate.names(shown, include: host)
        let hostName = isForHost ? host : nil
        // A name rather than an address, which not every library can check.
        let isAddress = ConnectionConfig.isIPAddress(host)
        let otherName = Self.checkable(names).first
        let name = isAddress ? otherName ?? hostName : hostName ?? otherName
        let isForItsHost = ServerTrust(serverName: host, anchors: nil).evaluate(trust)
        if isForItsHost || ServerTrust(serverName: nil, anchors: nil).evaluate(trust) {
            problem = isForItsHost ? nil : .otherName(names)
            let path = (SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []).map { SecCertificateCopyData($0) as Data }
            let missing = path.dropFirst().dropLast().filter { !chain.contains($0) }
            trusted = TrustedCertificate(certificate: data, authority: nil, name: name, isPublic: true, missing: Array(missing))
            return
        }
        let authority = Self.isSelfSigned(shown) ? data : Self.authority(of: chain, trust)
        trusted = TrustedCertificate(certificate: data, authority: authority, name: name)
        if !Self.isInForce(shown) {
            problem = .outOfDate
        } else {
            problem = authority == data ? .selfSigned : .unknownAuthority
        }
    }

    /// What to remember of the server of `config` that showed this; nil when
    /// its driver could not hold the server to it.
    package func known(for config: ConnectionConfig) -> KnownServer? {
        if config.driver == .sqlserver, summary == Self.sqlServerOwnName, let subject = trusted.ownSubject {
            return .encryptedOnly(subject: subject)
        }
        let checksNoAddress = [.postgres, .mysql, .redis].contains(config.driver) && config.throughSSHTunnel
        let isAddress = config.certificateHostName.map(ConnectionConfig.isIPAddress) == true
        let isWhole = config.driver != .sqlserver || trusted.missing.isEmpty
        if problem == nil, isWhole, !(checksNoAddress && isAddress) { return .verified }
        return trusted.canBeHeld(by: config.driver, throughSSHTunnel: config.throughSSHTunnel) ? .trusted([trusted]) : nil
    }

    /// The common name of the certificate that SQL Server makes for itself at
    /// each start while none is set up
    /// (https://learn.microsoft.com/en-us/sql/database-engine/configure-windows/configure-sql-server-encryption).
    private static let sqlServerOwnName = "SSL_Self_Signed_Fallback"

    /// What a library can check of `names`, plain names first: it takes no
    /// `*`, so one that `*.example.com` holds for stands for that, and not
    /// every library takes an address.
    static func checkable(_ names: [String]) -> [String] {
        let plain = names.filter { !$0.contains("*") && !ConnectionConfig.isIPAddress($0) }
        let examples: [String] = names.filter { $0.hasPrefix("*.") }.map { "any" + $0.dropFirst() }
        return plain + examples
    }

    /// The self-signed certificate in `chain` that the first one leads to.
    private static func authority(of chain: [Data], _ trust: SecTrust) -> Data? {
        chain.dropFirst().first { data in
            guard let certificate = SecCertificateCreateWithData(nil, data as CFData), isSelfSigned(certificate) else { return false }
            return isIssued(trust, by: data)
        }
    }

    /// Whether the certificates lead to `authority`. The rules of Apple for a
    /// server, such as how long a certificate may hold, are left out: an
    /// authority of one's own need not keep to them, and BoringSSL and OpenSSL,
    /// which check for some of the drivers, do not know them.
    static func isIssued(_ trust: SecTrust, by authority: Data) -> Bool {
        guard let root = SecCertificateCreateWithData(nil, authority as CFData) else { return false }
        return SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess
            && SecTrustSetAnchorCertificates(trust, [root] as CFArray) == errSecSuccess
            && SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess
            && SecTrustEvaluateWithError(trust, nil)
    }

    static func trust(_ chain: [Data]) -> SecTrust? {
        let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard !certificates.isEmpty else { return nil }
        var trust: SecTrust?
        SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateSSL(true, nil), &trust)
        return trust
    }

    private static func isSelfSigned(_ certificate: SecCertificate) -> Bool {
        guard let subject = SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?,
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) as Data?
        else { return false }
        return subject == issuer
    }

    static func isInForce(_ certificate: SecCertificate, at now: Date = Date()) -> Bool {
        guard let from = SecCertificateCopyNotValidBeforeDate(certificate) as Date?,
              let until = SecCertificateCopyNotValidAfterDate(certificate) as Date?
        else { return false }
        return from <= now && now <= until
    }

    /// The DNS names and addresses the certificate is made out to: its
    /// `subjectAltName` (https://www.rfc-editor.org/rfc/rfc5280#section-4.2.1.6).
    /// The Security framework gives them only with labels made for display.
    static func names(of certificate: SecCertificate) -> [String] {
        let bytes = [UInt8](SecCertificateCopyData(certificate) as Data)
        let identifier: [UInt8] = [0x06, 0x03, 0x55, 0x1D, 0x11]
        guard let found = bytes.firstRange(of: identifier) else { return [] }
        var rest = bytes[found.upperBound...]
        // The mark of a critical extension.
        if rest.first == 0x01 { _ = element(&rest) }
        guard var value = element(&rest)?.content, var names = element(&value)?.content else { return [] }
        var read: [String] = []
        while let entry = element(&names) {
            switch entry.tag {
            case 0x82 where entry.content.allSatisfy(isOfAName): read.append(String(decoding: entry.content, as: UTF8.self))
            case 0x87: if let address = address(Array(entry.content)) { read.append(address) }
            default: break
            }
        }
        return read
    }

    /// The names are shown in a sentence, which another character could turn
    /// into another one.
    private static func isOfAName(_ byte: UInt8) -> Bool {
        let character = Character(UnicodeScalar(byte))
        return character.isASCII && (character.isLetter || character.isNumber || "-._*".contains(character))
    }

    /// The next element of DER, taken off `bytes`; nil at the end and where
    /// the length does not fit.
    private static func element(_ bytes: inout ArraySlice<UInt8>) -> (tag: UInt8, content: ArraySlice<UInt8>)? {
        guard let tag = bytes.popFirst(), var length = bytes.popFirst().map(Int.init) else { return nil }
        if length >= 0x80 {
            let count = length - 0x80
            guard (1...3).contains(count), bytes.count >= count else { return nil }
            length = bytes.prefix(count).reduce(0) { $0 << 8 | Int($1) }
            bytes = bytes.dropFirst(count)
        }
        guard bytes.count >= length else { return nil }
        defer { bytes = bytes.dropFirst(length) }
        return (tag, bytes.prefix(length))
    }

    private static func address(_ bytes: [UInt8]) -> String? {
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let family = bytes.count == 4 ? AF_INET : AF_INET6
        guard [4, 16].contains(bytes.count), inet_ntop(family, bytes, &text, socklen_t(text.count)) != nil else { return nil }
        return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
