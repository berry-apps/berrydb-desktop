import Foundation
import GRDB

/// Takes the passwords out of names that were made from the host while it
/// held a whole URL, or a user and a password before the server. This is the
/// work of the migration `v247-connection-names`.
///
/// Frozen: a registered migration must do the same thing in every build, so
/// nothing here is shared with, or follows, the code that reads a pasted URL.
///
/// Only a name that is such a URL is changed: alone, behind the user name that
/// was put before the host, or with the word that a copy got at its end. A
/// name with other words in it is somebody's own. One without a scheme, as in
/// `ann:password@db.example`, is changed only where the saved host is the same.
enum ConnectionNameMigration {
    /// The endings of the names of copies, in each language of the app.
    private static let copyEndings = [" copy", " b\u{1EA3}n sao"]

    /// - Returns: whether a name was changed.
    static func removePasswords(_ db: Database) throws -> Bool {
        var isChanged = false
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT id, driverID, name, host, username FROM connection_profile
                WHERE name LIKE '%://%' OR name LIKE '%:%@%'
                """)
        for row in rows {
            guard let short = name(
                from: row["name"], driverID: row["driverID"], host: row["host"], username: row["username"]
            ) else { continue }
            let id: UUID = row["id"]
            try db.execute(sql: "UPDATE connection_profile SET name = ? WHERE id = ?", arguments: [short, id])
            isChanged = true
        }
        return isChanged
    }

    /// `user@host` in place of an address with a password, nil for any other
    /// name.
    /// - Parameters:
    ///   - host: the saved host. It tells whether the name was made from it, and
    ///     stands in for an address that can be read in two ways.
    static func name(from saved: String, driverID: String, host: String?, username: String?) -> String? {
        var text = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        var ending = ""
        while let copy = copyEndings.first(where: { text.hasSuffix($0) }) {
            text.removeLast(copy.count)
            ending = copy + ending
        }
        let made = madeFromHost(text, host: host, username: username)
        var user = made?.user
        let rest: Substring
        if let mark = text.range(of: "://") {
            var scheme = text[..<mark.lowerBound]
            if let at = scheme.lastIndex(of: "@") {
                user = String(scheme[..<at])
                scheme = scheme[scheme.index(after: at)...]
            }
            guard isScheme(scheme), user == username || user?.contains(where: \.isWhitespace) != true else { return nil }
            rest = text[mark.upperBound...]
        } else if let made {
            rest = made.address
        } else {
            return nil
        }
        let last = rest.lastIndex(of: "@")
        // Words behind the address are not part of a URL.
        guard !rest[(last ?? rest.startIndex)...].contains(where: \.isWhitespace) else { return nil }
        let end = rest.firstIndex { "/?#;".contains($0) } ?? rest.endIndex
        let (authority, tail) = (rest[..<end], rest[end...])
        let isInFront = last.map { at in rest[..<at].drop { $0 != ":" }.count > 1 } ?? false
        let isPassword = isInFront && (made != nil || !beginsWithPort(rest))
        guard isPassword || value(of: ["password", "passwd", "pwd"], in: tail) != nil else { return nil }

        // An `@` further back can belong to the password, which could then
        // begin where a host is looked for.
        guard !tail.contains("@") else { return fallback(driverID: driverID, host: host, username: username) + ending }
        var address = authority
        user = value(of: ["user"], in: tail).flatMap(decoded) ?? user
        if let at = authority.lastIndex(of: "@") {
            address = authority[authority.index(after: at)...]
            user = decoded(authority[..<at].prefix { $0 != ":" }) ?? user
        }
        let found = server(address, keepsBrackets: ["mongodb", "qdrant", "elasticsearch", "dynamodb"].contains(driverID))
        guard !found.isEmpty else { return fallback(driverID: driverID, host: host, username: username) + ending }
        return joined(user, found) + ending
    }

    /// The two parts of a name that is nothing but the saved host, alone or
    /// behind the user name; nil for any other. A port that was written behind
    /// the host is saved apart from it and is still in the name.
    private static func madeFromHost(_ text: String, host: String?, username: String?) -> (user: String?, address: Substring)? {
        guard let host, !host.isEmpty else { return nil }
        for user in [nil, username] {
            let front = user.map { "\($0)@" } ?? ""
            guard text.hasPrefix(front + host) else { continue }
            let address = text.dropFirst(front.count), port = address.dropFirst(host.count)
            if port.isEmpty || isPort(port) { return (user, address) }
        }
        return nil
    }

    private static func isScheme(_ text: Substring) -> Bool {
        let name = text.lowercased().hasPrefix("jdbc:") ? text.dropFirst(5) : text
        return name.first?.isLetter == true
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }
    }

    /// Whether the address is a server with its port, or a list of them, and
    /// something else follows. In `http://localhost:9200 @home` no password
    /// stands before the `@`.
    private static func beginsWithPort(_ address: Substring) -> Bool {
        let servers = address.prefix { !$0.isWhitespace && !"/?#".contains($0) }
        guard servers.endIndex < address.endIndex else { return false }
        return servers.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { server in
            let end = server.hasPrefix("[") ? server.drop { $0 != "]" } : server
            return isPort(end.drop { $0 != ":" })
        }
    }

    /// Whether `text` is a colon and the number of a port.
    private static func isPort(_ text: Substring) -> Bool {
        let digits = text.dropFirst()
        return text.first == ":" && digits.first?.isNumber == true && UInt16(digits) != nil
    }

    /// The saved host, where it was put right since, else the kind of server.
    private static func fallback(driverID: String, host: String?, username: String?) -> String {
        guard let host, !host.isEmpty, !host.contains(where: { $0.isWhitespace || "@/?#;".contains($0) }) else { return driverID }
        return joined(username, host)
    }

    private static func joined(_ user: String?, _ host: String) -> String {
        guard let user, !user.isEmpty else { return host }
        return "\(user)@\(host)"
    }

    /// The first server of a list, without its port.
    private static func server(_ address: Substring, keepsBrackets: Bool) -> String {
        let first = address.prefix { $0 != "," }
        guard first.hasPrefix("["), let close = first.lastIndex(of: "]") else { return String(first.prefix { $0 != ":" }) }
        let host = keepsBrackets ? first[...close] : first[..<close].dropFirst()
        return host.replacingOccurrences(of: "%25", with: "%")
    }

    private static func value(of names: Set<String>, in parameters: Substring) -> Substring? {
        for parameter in parameters.split(whereSeparator: { "?&#;".contains($0) }) {
            let parts = parameter.split(separator: "=", maxSplits: 1)
            if parts.count == 2, names.contains(parts[0].lowercased()) { return parts[1] }
        }
        return nil
    }

    private static func decoded(_ text: Substring) -> String? {
        text.isEmpty ? nil : text.removingPercentEncoding ?? String(text)
    }
}
