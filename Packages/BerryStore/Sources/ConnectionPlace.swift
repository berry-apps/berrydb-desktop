import BerryDriverKit
import Foundation
import GRDB

extension ConnectionProfile {
    /// Tells whether what was kept for `database` of the connection is of
    /// where it leads now: a hash of its engine, host, port, database and
    /// file. How it signs in and what it is called do not count. Pass the
    /// database that the kept thing is of, or `self.database` for the one the
    /// connection opens by itself.
    ///
    /// On MySQL and MariaDB the database does not count, because it is a
    /// schema there and the names of tables carry it. Through an SSH tunnel to
    /// a database on the SSH server itself, such as `localhost`, the host and
    /// port of that server count; to any other host they do not, so another
    /// server to jump through is no new place. No database stands for the user
    /// name on PostgreSQL. On SQL Server it stays unnamed: only the server
    /// knows the default database of a login.
    ///
    /// The value is stored, so what goes into it cannot change: every
    /// connection would seem to have moved. For that reason nothing here asks
    /// how a host is shown. A short hash of a host can be guessed, so it
    /// belongs in no log and in no file that leaves this Mac.
    public func placeFingerprint(database: String?) -> String {
        let address = Self.address(in: host ?? "")
        // DynamoDB without a host is the service of AWS.
        let isLocal = address.host.isEmpty ? driver != .sqlite && driver != .dynamodb : ConnectionConfig.isThisMac(address.host)
        let isOnSSHServer = sshEnabled && isLocal
        var place = isOnSSHServer ? "" : isLocal ? "localhost" : address.host
        var port = port ?? driver?.defaultPort
        if driver == .libsql {
            // The only driver that takes a URL. The scheme gives the port alone.
            let isPlain = address.scheme.map { $0 == "http" } ?? (knownTLSMode == .disable)
            place += address.path
            port = address.port ?? self.port ?? (isPlain ? 80 : 443)
        }
        var parts: [String?] = [driverID, place, port.map { String($0) }, placeDatabase(database), filePath]
        if isOnSSHServer {
            // Without a host or a port of its own, a linked connection has
            // those of the SSH config file.
            let typed = Self.address(in: sshHost ?? "").host
            let sshPort = sshPort ?? (sshConfigHost == nil ? 22 : nil)
            parts += [typed.isEmpty ? sshConfigHost?.lowercased() : typed, sshPort.map { String($0) }]
        }
        // No part can hold the separator: a text is stored up to its first U+0000.
        return ContentHash.fnv1a64(parts.map { $0 ?? "" }.joined(separator: "\0"))
    }

    private func placeDatabase(_ name: String?) -> String? {
        switch driver {
        case .mysql: nil
        // The server takes the user's name for the database
        // (https://www.postgresql.org/docs/current/protocol-message-formats.html).
        case .postgres where name?.isEmpty != false: username.flatMap { $0.isEmpty ? nil : $0 } ?? "postgres"
        default: name
        }
    }

    /// The parts of a saved host, which can be a whole URL
    /// (https://www.rfc-editor.org/rfc/rfc3986#section-3). A user, a password
    /// and a query are left out. An IPv6 address has no brackets.
    private static func address(in text: String) -> (scheme: String?, host: String, port: Int?, path: String) {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        var scheme: String?
        if let mark = rest.range(of: "://") {
            scheme = rest[..<mark.lowerBound].lowercased()
            rest = rest[mark.upperBound...]
        }
        let end = rest.unicodeScalars.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        let pathEnd = rest[end...].unicodeScalars.firstIndex { $0 == "?" || $0 == "#" } ?? rest.endIndex
        var path = rest[end..<pathEnd]
        if path.hasSuffix("/") { path.removeLast() }

        var host = rest[..<end]
        if let at = host.unicodeScalars.lastIndex(of: "@") { host = host[host.unicodeScalars.index(after: at)...] }
        var port: Int?
        // An IPv6 address without brackets has more than one colon and no port.
        if let colon = host.lastIndex(of: ":"),
           host.hasPrefix("[") ? host[..<colon].hasSuffix("]") : host.firstIndex(of: ":") == colon {
            port = Int(host[host.index(after: colon)...])
            host = host[..<colon]
        }
        return (scheme, ConnectionConfig.unbracketed(String(host)).lowercased(), port, String(path))
    }
}

extension BerryStore {
    /// What was kept for where `before` led is now of where `after` leads: the
    /// same file, at another path. What is kept for that place already stays
    /// as it is.
    static func movePlace(from before: ConnectionProfile, to after: ConnectionProfile, _ db: Database) throws {
        let old = before.placeFingerprint(database: before.database), new = after.placeFingerprint(database: after.database)
        guard old != new else { return }
        let columns = [
            ("schema_stats_series", "place"), ("schema_stats_failure", "place"), ("schema_change", "place"), ("daily_review", "place"),
            ("schema_graph_state", "statsPlace"), ("schema_graph_state", "routinesPlace"),
            ("schema_graph_state", "routinesListedPlace"), ("measurement", "place"),
        ]
        for (table, column) in columns {
            // Some have one row for each place.
            try db.execute(
                sql: "UPDATE OR IGNORE \(table) SET \(column) = ? WHERE profileID = ? AND \(column) = ?", arguments: [new, after.id, old]
            )
        }
        // A text has the place of its own database.
        let catalogs = try String.fetchAll(
            db, sql: "SELECT DISTINCT catalog FROM schema_annotation WHERE profileID = ?", arguments: [after.id]
        )
        for catalog in catalogs {
            let name = SchemaNamespace.read(catalog)
            try db.execute(
                sql: "UPDATE schema_annotation SET place = ? WHERE profileID = ? AND catalog = ? AND place = ?",
                arguments: [after.placeFingerprint(database: name), after.id, catalog, before.placeFingerprint(database: name)]
            )
        }
    }
}
