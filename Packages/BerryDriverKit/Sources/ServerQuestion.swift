import Foundation

/// What only a person can decide about the server of a connection. It is
/// thrown before anything about the account is sent. Where nobody can be
/// asked, its text says what was found and what to do next.
public struct ServerQuestion: LocalizedError, Hashable, Identifiable, Sendable {
    public enum Finding: Hashable, Sendable {
        case certificate(ServerCertificate)
        case withoutTLS
    }

    public let driver: DriverID
    public let host: String
    public let port: Int
    public let finding: Finding
    /// What was remembered of a server that is not the same any more.
    public let before: KnownServer?
    /// What to remember when the person agrees: how the driver can hold the
    /// server to what it showed, else that it goes on without a check.
    public let answer: KnownServer
    /// What to remember instead when the person says that the server makes a
    /// new certificate at each start; nil where nothing points to that.
    public let answerForNewOnes: KnownServer?
    public let isThroughSSHTunnel: Bool
    /// `ConnectionConfig.asksForTLS`.
    public let addressAsksForTLS: Bool

    /// About a server of `config`, which `check` looked at.
    package init(_ config: ConnectionConfig, at check: ServerProbe, finding: Finding, before: KnownServer? = nil) {
        (driver, host, port) = (config.driver, check.checkedName, check.shownPort)
        (self.finding, self.before) = (finding, before)
        (isThroughSSHTunnel, addressAsksForTLS) = (config.throughSSHTunnel, config.asksForTLS)
        guard case .certificate(let shown) = finding else {
            (answer, answerForNewOnes) = (.withoutTLS, nil)
            return
        }
        let trusted = before?.certificates ?? []
        answer = switch shown.known(for: config) {
        case .trusted(let new)?: .trusted(new.reduce(trusted) { $0.adding($1) })
        case let known: known ?? .encryptedOnly(subject: nil)
        }
        let subject = shown.trusted.ownSubject
        let isLikeOneBefore = trusted.contains { $0.certificate != shown.trusted.certificate && $0.ownSubject == subject }
        answerForNewOnes = subject != nil && isLikeOneBefore ? .encryptedOnly(subject: subject) : nil
    }

    public var id: Self { self }
    public var server: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    /// The address leads to this Mac, not through the app's own SSH tunnel.
    public var isOnThisMac: Bool { !isThroughSSHTunnel && ConnectionConfig.isThisMac(host) }

    /// The server was safe before and is not any more, which hardly ever
    /// happens by itself. A server on this Mac is often set up anew.
    public var isAlarming: Bool {
        switch (finding, before) {
        case (.withoutTLS, let before?): before != .withoutTLS && !isOnThisMac
        case (.certificate, .verified?): true
        default: false
        }
    }

    /// The server is known by other certificates than this one. A renewal and
    /// another node of a cluster look like this.
    public var isAnotherCertificate: Bool {
        guard case .certificate(let shown) = finding, let known = before?.certificates, !known.isEmpty else { return false }
        return !known.contains { $0.certificate == shown.trusted.certificate }
    }

    /// The connection would go on without knowing the server.
    public var isWithoutCheck: Bool { answer.isEncryptedOnly }

    /// What is wrong, for the person to read.
    public var explanation: String {
        guard case .certificate(let shown) = finding else {
            if addressAsksForTLS {
                return L("The address you entered for this connection asks for encryption, but the server does not offer it.") + " " + riskWithoutTLS
            }
            return isAlarming
                ? L("This server used to offer encryption and no longer does. Continue only if you expected this. Otherwise someone on the network may be holding the encryption back to read what is sent.")
                : L("This server does not offer encryption. Others on the network can read what is sent and may get the password.")
        }
        if isAnotherCertificate {
            let change = L("The server has another certificate than the ones you trusted. That is usual after a renewal, and where several servers share one address. If neither can be the case here, cancel: another server may be answering in its place.")
            guard answer.certificates.passesAnyName(on: driver) else { return change }
            return change + " " + L("The certificates have no name in common. If you trust this one too, BerryDB accepts every certificate of the same authority for this connection.")
        }
        if isAlarming {
            return reason(of: shown) + " " + L("Until now this Mac could verify the certificate of the server. The one it has now cannot be verified. Continue only if you expected this. Otherwise another server may be answering in its place.")
        }
        return reason(of: shown)
    }

    /// What going on without encryption means, said after what the address
    /// asks for.
    private var riskWithoutTLS: String {
        if isAlarming {
            return L("It did so before. Continue only if you expected this. Otherwise someone on the network may be holding the encryption back to read what is sent.")
        }
        if isThroughSSHTunnel {
            return L("The SSH tunnel protects what is sent only as far as the SSH server. From there to the database, others may read it, including the password.")
        }
        if isOnThisMac {
            return L("The address leads to this Mac. BerryDB cannot see whether it goes on from here, for example through a tunnel of another program.")
        }
        return L("Others on the network can read what is sent and may get the password.")
    }

    private func reason(of shown: ServerCertificate) -> String {
        if driver == .sqlserver, case .encryptedOnly(subject: _?) = answer {
            return L("This server has no certificate of its own and makes a new one at each start, so BerryDB cannot recognize it. The connection is always encrypted, but another server could answer in its place. BerryDB does not ask again.")
        }
        switch shown.problem {
        case .selfSigned:
            return L("The server issued its certificate itself, so nothing confirms that this is the right server.")
        case .otherName(let names) where !names.isEmpty:
            return String(
                localized: "The certificate of the server is made out to \(names.prefix(3).joined(separator: ", ")), not to \(host).",
                bundle: driverKitModuleBundle)
        case .outOfDate:
            return L("The certificate of the server has expired or is not valid yet.")
        case nil:
            return L("The certificate of the server is in order, but this kind of database cannot be made to check it here.")
        case .unknownAuthority, .otherName:
            return L("The certificate of the server comes from an authority this Mac does not know, for example one of your company.")
        }
    }

    /// What is wrong and that nothing was sent, where the question is asked
    /// beside it.
    public var refusal: String {
        explanation + " " + L("BerryDB did not sign in, and sent neither a user name nor a password.")
    }

    public var errorDescription: String? {
        refusal + " " + L("To decide how to go on, open the connection in BerryDB.")
    }

    /// How the file of a certificate authority vouches for the server.
    public enum FileCheck: Equatable, Sendable {
        /// The connection goes on with the file in this mode.
        case mode(TLSMode)
        /// The file held the authority that the server did not show.
        case known(KnownServer)
        case notIssued
    }

    /// Throws when the file at `path` holds no certificate.
    public func check(withCAFile path: String) throws -> FileCheck {
        let anchors = try ServerTrust.certificates(inPEMFile: path)
        guard case .certificate(let shown) = finding, let trust = ServerCertificate.trust(shown.chain) else { return .notIssued }
        // The drivers on SwiftNIO SSL check no address behind a tunnel.
        let checksHost = !isThroughSSHTunnel || !ConnectionConfig.isIPAddress(host)
            || ![.postgres, .mysql, .redis].contains(driver)
        if checksHost, ServerTrust(serverName: host, anchors: anchors).evaluate(trust) { return .mode(.verifyFull) }
        guard ServerTrust(serverName: nil, anchors: anchors).evaluate(trust) else { return .notIssued }
        guard driver == .redis else { return .mode(.verifyCA) }
        // Redis checks the name in every mode, so it goes by the authority
        // and the name that the certificate has.
        guard let authority = anchors.first(where: { ServerCertificate.isIssued(trust, by: $0) }) else { return .notIssued }
        let name = shown.trusted.name.flatMap { ConnectionConfig.isIPAddress($0) ? nil : $0 }
        let new = TrustedCertificate(certificate: shown.trusted.certificate, authority: authority, name: name)
        return .known(.trusted((before?.certificates ?? []).adding(new)))
    }

    /// What a driver says that finds another certificate than those the
    /// server is known by, without seeing which.
    package static var anotherCertificate: String {
        L("BerryDB did not sign in, because the server did not show the certificate it is known by, or did not agree to encrypt the whole connection. Open the connection again in BerryDB to see its certificate.")
    }

    package static var certificateNotUsable: String {
        L("BerryDB cannot check the certificate of this server any more, for example because it has expired. Open the connection in BerryDB, or choose the file of your certificate authority in the TLS settings of the connection.")
    }

    static var certificateNotUsableByTool: String {
        L("The certificate of this server can be checked by BerryDB, but not by the client tool this needs. Enter the host as the certificate names it, or choose the file of your certificate authority in the TLS settings of the connection.")
    }

    static var notMetYet: String {
        L("BerryDB does not know the server of this connection. Open the connection in BerryDB first.")
    }
}

private func L(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: driverKitModuleBundle)
}
