import BerryDriverKit
import Foundation

/// The parts of a connection URL that was pasted as a host, such as
/// `postgresql://user:password@host:5432/database`, so that each goes to its
/// own field and the password to the Keychain. A MongoDB URL has more parts:
/// `MongoConnectionURI`.
struct PastedServerURL: Equatable {
    var host: String
    var port: Int?
    var username: String?
    var password: String?
    var database: String?
    /// Nil when the URL does not say it.
    var tlsMode: TLSMode?

    /// Nil for a text that is no URL and for one that can be read in two
    /// ways, such as one with an `@` after the first slash: a password can
    /// hold either, and a wrong guess would send it to another server.
    init?(_ text: String, driver: DriverID) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mark = text.range(of: "://") else { return nil }
        let scheme = text[..<mark.lowerBound].lowercased()
        let rest = text[mark.upperBound...]
        let end = rest.firstIndex(where: { "/?#".contains($0) }) ?? rest.endIndex
        let (authority, tail) = (rest[..<end], rest[end...])
        guard !tail.contains("@") else { return nil }

        var address = authority
        if let at = authority.lastIndex(of: "@") {
            address = authority[authority.index(after: at)...]
            let signIn = authority[..<at].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            username = Self.decoded(signIn[0])
            if signIn.count == 2 { password = Self.decoded(signIn[1]) }
        }

        let isHTTP = [.qdrant, .elasticsearch, .dynamodb].contains(driver)
        guard let server = Self.server(address, keepsBrackets: isHTTP) else { return nil }
        (host, port) = server

        let path = tail.prefix { $0 != "?" && $0 != "#" }.drop { $0 == "/" }
        if !path.isEmpty {
            // The drivers that speak HTTP ask at the root of the server.
            guard !isHTTP, !path.contains("/") else { return nil }
            database = Self.decoded(path)
        }

        // The query of libpq and of JDBC can name the user and the password:
        // https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-CONNSTRING-URIS
        let query = tail.drop { $0 != "?" }.dropFirst().prefix { $0 != "#" }
        var asksForTLS = scheme == "https" || scheme == "rediss"
        for item in query.split(separator: "&") {
            let pair = item.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let value = Self.decoded(pair[1]) else { continue }
            switch pair[0].lowercased().filter(\.isLetter) {
            case "user": username = username ?? value
            case "password": password = password ?? value
            case "sslmode":
                tlsMode = Self.tlsMode(named: value)
            case "ssl", "tls", "usessl", "usetls", "requiressl", "encrypt":
                let refusals = ["false", "0", "no", "off", "disable", "disabled", "optional", "prefer", "preferred"]
                asksForTLS = asksForTLS || !refusals.contains(value.lowercased())
            default: break
            }
        }
        if scheme == "http" { tlsMode = .disable }
        // Where a URL says both, encryption wins.
        if asksForTLS, tlsMode?.verifiesCertificate != true { tlsMode = .require }
    }

    /// A mode by its name in libpq or in MySQL, which writes `VERIFY_CA`:
    /// https://dev.mysql.com/doc/refman/8.4/en/connection-options.html#option_general_ssl-mode
    private static func tlsMode(named name: String) -> TLSMode? {
        let name = name.lowercased().filter(\.isLetter)
        let ofMySQL: [String: TLSMode] = [
            "disabled": .disable, "preferred": .prefer, "required": .require, "verifyidentity": .verifyFull,
        ]
        return ofMySQL[name] ?? TLSMode.allCases.first { $0.rawValue.lowercased() == name }
    }

    /// `user@host` or `ssh://user@host:port` in the field of an SSH host.
    init?(sshHost text: String) {
        let isURL = text.contains("://")
        guard isURL || text.contains("@") else { return nil }
        self.init(isURL ? text : "ssh://" + text, driver: .postgres)
        guard database == nil else { return nil }
    }

    /// The TLS mode for a form that has `chosen`. A URL never takes the check
    /// of the certificate away, which the person chose.
    static func tlsMode(_ asked: TLSMode?, over chosen: TLSMode) -> TLSMode {
        guard let asked, !chosen.verifiesCertificate || asked == .verifyFull else { return chosen }
        return asked
    }

    /// Whether the mode a URL names goes against the "Automatic" setting,
    /// which does all that `prefer` and `require` ask for, and more: it
    /// encrypts or asks, and it checks the server.
    static func leavesAutomatic(_ asked: TLSMode) -> Bool { asked != .prefer && asked != .require }

    /// Whether `new` came into the field in one go. A URL that is typed has a
    /// host from its first letter on.
    static func isPasted(_ new: String, over old: String) -> Bool {
        let isTyped = new.count == old.count + 1 && new.hasPrefix(old)
        return !isTyped && !old.hasPrefix(new)
    }

    private static func decoded(_ text: Substring) -> String? {
        text.isEmpty ? nil : text.removingPercentEncoding ?? String(text)
    }

    /// An HTTP address keeps the brackets of an IPv6 address; the other
    /// drivers look the host up without them.
    private static func server(_ address: Substring, keepsBrackets: Bool) -> (host: String, port: Int?)? {
        var host = address
        var portText: Substring?
        if address.hasPrefix("["), let close = address.lastIndex(of: "]") {
            host = address[...close]
            let after = address[address.index(after: close)...]
            guard after.isEmpty || after.hasPrefix(":") else { return nil }
            if !after.isEmpty { portText = after.dropFirst() }
            if !keepsBrackets { host = host.dropFirst().dropLast() }
            // The `%` before a zone is written as `%25` in a URL (RFC 6874).
            host = Substring(host.replacingOccurrences(of: "%25", with: "%"))
        } else if let colon = address.firstIndex(of: ":") {
            host = address[..<colon]
            portText = address[address.index(after: colon)...]
        }
        guard ServerAddressRule.allows(String(host)) else { return nil }
        guard let portText else { return (String(host), nil) }
        guard let port = Int(portText), (1...65535).contains(port) else { return nil }
        return (String(host), port)
    }
}
