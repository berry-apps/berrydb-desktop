import BerryDriverKit
import Foundation

/// Parses a pasted `mongodb://` connection string into the Connection sheet's
/// Host/Port/Username/Password/Database/TLS fields ("paste a URI" convenience).
/// Deliberately **unidirectional** (paste → fields populate once) — not a live bidirectional URI↔fields sync.
/// Pure/free of SwiftUI so it's unit-testable on its own.
public enum MongoConnectionURI {
    public struct ParsedFields: Equatable {
        public var host: String
        public var port: Int
        public var username: String?
        public var password: String?
        /// The database the connection works in, the path of the URI.
        public var database: String?
        /// `authSource`, the database that holds the user. Nil when the
        /// database of the path does; "admin" when a URI with a user names
        /// neither:
        /// https://www.mongodb.com/docs/manual/reference/connection-string-options/#mongodb-urioption-urioption.authSource.
        public var authDatabase: String?
        /// `nil` means the URI didn't specify TLS — the caller should leave
        /// the sheet's current TLS mode untouched rather than forcing `.disable`.
        public var tlsMode: TLSMode?
        /// Replica-set seed members beyond `host`/`port`, from a
        /// comma-separated host list — `"host:port"` entries, empty when the
 /// URI named only one host (replica-set v1).
        public var additionalHosts: [String]
        /// `replicaSet=<name>` query param, if present.
        public var replicaSet: String?
        /// `authMechanism=<name>`; nil when the URI names none.
        public var authMechanism: MongoAuthMechanism?
        /// `appName=<name>`, if present.
        public var appName: String?

        public init(
            host: String, port: Int, username: String? = nil, password: String? = nil,
            database: String? = nil, tlsMode: TLSMode? = nil,
            additionalHosts: [String] = [], replicaSet: String? = nil,
            authMechanism: MongoAuthMechanism? = nil, appName: String? = nil, authDatabase: String? = nil
        ) {
            self.host = host
            self.port = port
            self.username = username
            self.password = password
            self.database = database
            self.tlsMode = tlsMode
            self.additionalHosts = additionalHosts
            self.replicaSet = replicaSet
            self.authMechanism = authMechanism
            self.appName = appName
            self.authDatabase = authDatabase
        }
    }

    /// No case carries text of the URI, since any of it can be part of a
    /// mistyped password. A mechanism is named from the fixed list of
    /// `MongoAuthMechanism`:
    /// https://github.com/mongodb/specifications/blob/master/source/connection-string/connection-string-spec.md#disclosure-of-sensitive-values.
    public enum ParseError: Error, Equatable {
        /// Doesn't start with "mongodb://" (and isn't the +srv case below).
        case notMongoDBScheme
        /// "mongodb+srv://" — needs DNS SRV lookup, not implemented
 /// (tracked as a known gap).
        case srvNotSupported
        case missingHost
        case malformed
        /// The user name or password has a character that must be escaped,
        /// or leaves two ways to read the URI.
        case credentialsNotEncoded
        /// A host that is none, or a port out of range. An unescaped
        /// character in the password can be the cause of this too.
        case invalidHosts
        /// A mechanism of the specification the driver does not have.
        case unsupportedAuthMechanism(String)
        case unknownAuthMechanism

        public var message: String {
            switch self {
            case .notMongoDBScheme:
                L("Not a valid MongoDB URI — must start with “mongodb://”.")
            case .srvNotSupported:
                L("“mongodb+srv://” isn't supported yet — DNS SRV lookup isn't implemented. Paste a single mongodb://host:port URI instead.")
            case .missingHost:
                L("No host found in this URI.")
            case .malformed:
                L("Could not parse this URI.")
            case .credentialsNotEncoded:
                L("The username and password must be percent-encoded: a character such as @, : or / has to be escaped.")
            case .invalidHosts:
                L("Could not read the hosts in this URI. A port is a number from 1 to 65535, and the username and password must be percent-encoded.")
            case .unsupportedAuthMechanism(let name):
                L("The authentication mechanism \(name) isn't supported. Use SCRAM-SHA-256 or SCRAM-SHA-1.")
            case .unknownAuthMechanism:
                L("This URI names an unknown authentication mechanism. Use SCRAM-SHA-256 or SCRAM-SHA-1.")
            }
        }
    }

    private static let scheme = "mongodb://"
    private static let srvScheme = "mongodb+srv://"

    /// Supports: `mongodb://[username:password@]host1[:port1][,host2[:port2]...][/database][?options]`
    /// with URL-decoded credentials, default port 27017, and the `authSource`/
    /// `authMechanism`/`appName`/`tls`/`ssl`/`replicaSet` query params (see
    /// field-level comments below).
    /// A comma-separated host list becomes `host`/`additionalHosts` — replica
 /// set seeds (v1: seeds tried in order to find
    /// the primary at connect time, no topology monitoring). Rejects
    /// `mongodb+srv://` outright instead of guessing — see `ParseError`.
    public static func parse(_ uriString: String) -> Result<ParsedFields, ParseError> {
        let trimmed = uriString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(srvScheme) {
            return .failure(.srvNotSupported)
        }
        guard trimmed.lowercased().hasPrefix(scheme) else {
            return .failure(.notMongoDBScheme)
        }
        var rest = trimmed.dropFirst(scheme.count)
        guard !rest.isEmpty else { return .failure(.missingHost) }

        // Options start at the first "?", and are split off first: their
        // values may hold an unescaped "/" or "@".
        var queryString: String?
        if let qIndex = rest.firstIndex(of: "?") {
            queryString = String(rest[rest.index(after: qIndex)...])
            rest = rest[..<qIndex]
        }

        var username: String?
        var password: String?
        if let atIndex = rest.lastIndex(of: "@") {
            let userinfo = rest[..<atIndex]
            guard !userinfo.isEmpty else { return .failure(.malformed) }
            guard !readsAsHostsAndDatabase(rest), let decoded = decodeUserinfo(userinfo) else {
                return .failure(.credentialsNotEncoded)
            }
            guard !decoded.username.isEmpty else { return .failure(.malformed) }
            username = decoded.username
            password = decoded.password
            rest = rest[rest.index(after: atIndex)...]
        } else if let queryString, hasAtSignInOptionName(queryString) {
            return .failure(.credentialsNotEncoded)
        }

        let (hostList, databasePart) = splitDatabase(rest)
        guard !hostList.isEmpty else { return .failure(.missingHost) }
        // A comma-separated host list becomes the first host/port pair plus
        // `additionalHosts`, with the default port filled in so that the
        // `ConnectionConfig.additionalHosts` entries are unambiguous.
        guard let hosts = parseHosts(hostList) else { return .failure(.invalidHosts) }
        guard let first = hosts.first else { return .failure(.missingHost) }
        let additionalHosts = hosts.dropFirst().map { "\($0.host):\($0.port ?? 27017)" }

        var authSource: String?
        var tlsMode: TLSMode?
        var replicaSet: String?
        var authMechanism: MongoAuthMechanism?
        var appName: String?
        if let queryString {
            for pair in queryString.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                switch String(parts[0]).lowercased() {
                case "authsource":
                    authSource = percentDecode(String(parts[1]))
                case "tls", "ssl":
                    switch parts[1].lowercased() {
                    case "true": tlsMode = .require
                    // A URI that says both keeps TLS.
                    case "false": tlsMode = tlsMode ?? .disable
                    default: break
                    }
                case "replicaset":
                    replicaSet = percentDecode(String(parts[1]))
                case "authmechanism":
                    do {
                        authMechanism = try MongoAuthMechanism(named: percentDecode(String(parts[1])) ?? "")
                    } catch MongoAuthMechanism.NameError.unsupported(let name) {
                        return .failure(.unsupportedAuthMechanism(name))
                    } catch {
                        return .failure(.unknownAuthMechanism)
                    }
                case "appname":
                    appName = percentDecode(String(parts[1]))
                default:
                    break
                }
            }
        }

        let database = databasePart.flatMap(percentDecode)
        if authSource == nil, database == nil, username != nil { authSource = "admin" }

        return .success(ParsedFields(
            host: first.host,
            port: first.port ?? 27017,
            username: username,
            password: password,
            database: database,
            tlsMode: tlsMode,
            additionalHosts: additionalHosts,
            replicaSet: replicaSet,
            authMechanism: authMechanism,
            appName: appName,
            authDatabase: authSource
        ))
    }

    /// User name and password of `userinfo`; nil when it breaks a rule the
    /// specification makes an error: an "@", a second ":", or a "%" that
    /// starts no escape. Other reserved characters may stand unescaped, "/"
    /// among them, which base64 account keys contain:
    /// https://github.com/mongodb/specifications/blob/master/source/connection-string/connection-string-spec.md#userinfo-optional.
    private static func decodeUserinfo(_ userinfo: Substring) -> (username: String, password: String?)? {
        let parts = userinfo.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, !userinfo.contains("@"), let username = percentDecode(String(parts[0])) else { return nil }
        guard parts.count == 2 else { return (username, nil) }
        guard let password = percentDecode(String(parts[1])) else { return nil }
        return (username, password)
    }

    /// Whether `rest`, whose last "@" comes after a "/", is also a host list
    /// followed by a database name with an "@" in it: `db1:27017/a@b` is
    /// either that or the user `db1` on the host `b`. Guessing could send a
    /// password to the wrong server.
    private static func readsAsHostsAndDatabase(_ rest: Substring) -> Bool {
        let (hostList, database) = splitDatabase(rest)
        guard let database, database.contains("@"), !hostList.contains("@") else { return false }
        // The characters the specification keeps out of a database name.
        let prohibited: Set<Character> = ["/", "\\", " ", "\"", "$"]
        return !database.contains(where: prohibited.contains) && parseHosts(hostList)?.isEmpty == false
    }

    /// Whether an option's name has an "@", which no option does. The "?"
    /// before it is then part of a password: `alice:123?cret@db1` would
    /// otherwise be the host `alice` with the start of the password as its
    /// port, which the form and connection errors show. Values are left
    /// alone, since they may have an unescaped "@".
    private static func hasAtSignInOptionName(_ options: String) -> Bool {
        options.split(separator: "&").contains { option in
            option.prefix { $0 != "=" }.contains("@")
        }
    }

    /// Splits at the first "/". The database is nil when nothing follows.
    private static func splitDatabase(_ rest: Substring) -> (hostList: Substring, database: String?) {
        guard let slashIndex = rest.firstIndex(of: "/") else { return (rest, nil) }
        let database = rest[rest.index(after: slashIndex)...]
        return (rest[..<slashIndex], database.isEmpty ? nil : String(database))
    }

    /// RFC 3986 percent-decoding (NOT form/`+`-as-space decoding — a literal
    /// `+` in a Mongo URI credential stays a `+`).
    private static func percentDecode(_ raw: String) -> String? {
        raw.removingPercentEncoding
    }

    /// The hosts of a comma-separated list, nil when one of them is not
    /// `host`, `host:port` or either with an IPv6 address in brackets.
    private static func parseHosts(_ list: Substring) -> [(host: String, port: Int?)]? {
        var hosts: [(host: String, port: Int?)] = []
        for entry in list.split(separator: ",") {
            let hostEnd = entry.hasPrefix("[")
                ? entry.firstIndex(of: "]").map { entry.index(after: $0) }
                : entry.firstIndex(of: ":") ?? entry.endIndex
            guard let hostEnd, hostEnd > entry.startIndex else { return nil }
            var port: Int?
            if hostEnd < entry.endIndex {
                let digits = entry[entry.index(after: hostEnd)...]
                guard entry[hostEnd] == ":", digits.allSatisfy({ ("0"..."9").contains($0) }),
                      let number = Int(digits), (1...65535).contains(number)
                else { return nil }
                port = number
            }
            hosts.append((String(entry[..<hostEnd]), port))
        }
        return hosts
    }
}
