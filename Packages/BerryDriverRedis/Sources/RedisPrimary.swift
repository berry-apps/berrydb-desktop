import BerryDriverKit
import BerryKeyValueKit
import Foundation
import NIOSSL

/// The primary that a replica names.
struct RedisPrimary: Equatable {
    /// `REDIRECT host:port`, what a replica answers to a read or a write of a
    /// client that said `CLIENT CAPA redirect`
    /// (https://valkey.io/commands/client-capa/). Only the last colon
    /// separates the port, since an IPv6 address has some too.
    static let redirectMark = "REDIRECT "

    let host: String
    let port: Int

    init?(redirect message: String) {
        guard message.hasPrefix(Self.redirectMark) else { return nil }
        let address = message.dropFirst(Self.redirectMark.count)
        guard let colon = address.lastIndex(of: ":") else { return nil }
        self.init(host: String(address[..<colon]), port: Int(address[address.index(after: colon)...]))
    }

    /// A replica answers ROLE with "slave", then the host and the port of its
    /// primary (https://valkey.io/commands/role/).
    init?(role reply: KeyValueReply) {
        let items = reply.items
        guard items.count >= 3, items[0].text == "slave", let host = items[1].text else { return nil }
        self.init(host: host, port: items[2].integer)
    }

    private init?(host: String, port: Int?) {
        guard let port, (1...65535).contains(port), !host.isEmpty else { return nil }
        (self.host, self.port) = (host, port)
    }

    /// Whether a replica says with `refusal` that it takes no writes.
    static func isReplicaRefusal(_ refusal: String) -> Bool {
        refusal.hasPrefix("READONLY ") || refusal.hasPrefix(redirectMark)
    }

    /// What to tell the person instead of `refusal`. Before Valkey 8, and
    /// without the redirect, it does not name the primary, and `role` is what
    /// the replica answered to ROLE. A login can lack the right to ask.
    static func text(for refusal: String, role: KeyValueReply?, throughTunnel: Bool) -> String {
        let primary = RedisPrimary(redirect: refusal) ?? role.flatMap { RedisPrimary(role: $0) }
        return ReplicaText.takesNoWrites(primary: primary?.address, throughTunnel: throughTunnel)
    }

    private var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    /// To which primaries a connection goes on by itself. It signs in there
    /// with the same user and password, so it goes only where they are safe.
    enum Following: Equatable {
        /// Through an SSH tunnel: the address is one of the network behind
        /// the tunnel, and a new connection would leave from this Mac. Nor
        /// where the server is reached through a socket without an address
        /// (`ConnectionConfig.needsSocketWithoutAddress`): the driver opens
        /// none for another server, and without one a certificate that lists
        /// only the dialed address would count.
        case never
        /// Without a certificate that says who the server is: only to the
        /// host the connection names.
        case sameHost(String)
        /// The client checks the certificate of each server against the host
        /// of the connection.
        case checked
    }
}

extension RedisPrimary.Following {
    /// An IP address as the host is not passed on for the check of the
    /// certificate, which is then compared with the address that is dialed.
    /// So such a connection follows only where the profile says which
    /// authority signs its servers. One that takes any certificate follows
    /// nowhere else.
    init(_ config: ConnectionConfig, tls: (configuration: TLSConfiguration, serverName: String?)?) {
        // A tunnel's socket, or the one that leads straight to the server.
        let hasSocket = config.tunnelSocketPath != nil || config.needsSocketWithoutAddress
        if config.throughSSHTunnel || hasSocket {
            self = .never
        } else if config.takesAnyCertificate {
            self = .sameHost(config.host ?? "127.0.0.1")
        } else if tls != nil, tls?.serverName != nil || (config.tlsMode.verifiesCertificate && config.caCertPath != nil) {
            self = .checked
        } else {
            self = .sameHost(config.host ?? "127.0.0.1")
        }
    }

    func leads(to primary: RedisPrimary) -> Bool {
        switch self {
        case .never: return false
        case .checked: return true
        case .sameHost(let own):
            let loopback = ["localhost", "127.0.0.1", "::1"]
            let (own, named) = (own.lowercased(), primary.host.lowercased())
            return own == named || (loopback.contains(own) && loopback.contains(named))
        }
    }
}
