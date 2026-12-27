import Foundation

/// What a host may look like, for the connection window, both kinds of SSH
/// tunnel and the list of trusted SSH servers.
public enum ServerAddressRule {
    /// Whether `host` is one name or address and nothing else. A URL and
    /// `user@host` hold other fields too, a password among them, and a control
    /// character ends the entry in a file with one server on each line. The
    /// backslash of a named SQL Server instance and the zone of an IPv6
    /// address are allowed.
    public static func allows(_ host: String) -> Bool {
        guard !host.isEmpty, !host.contains(where: \.isWhitespace) else { return false }
        return host.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: !"@/?#".unicodeScalars.contains(scalar)
            }
        }
    }

    /// `text`, a host as it was saved, with a mark in place of what can be a
    /// password. One that `allows` takes stays as it is. With an `@` in it
    /// everything from the first colon behind the scheme to the last `@` goes,
    /// because a password can hold any other character too.
    public static func withoutPassword(_ text: String) -> String {
        guard !allows(text) else { return text }
        // The word is looked for ahead and the name is then taken whole, once
        // each, so the time grows with the length of the text alone.
        var shown = text.replacingOccurrences(
            of: "([?&;](?=[^=?&;]*?(?:pass|pwd|secret|token|jwt|key))[^=?&;]*+=)[^&;]+", with: "$1\(passwordMark)",
            options: [.regularExpression, .caseInsensitive])
        guard let at = shown.lastIndex(of: "@") else { return shown }
        // Text before a scheme can be a user name, as in `ann@postgres://…`,
        // or the words of a name. A colon in the words has white space behind
        // it: `x://` behind any other colon can be part of a password.
        let words = "(?:[^:]*(?::(?=\\s)[^:]*)*\\s)?"
        let scheme = shown.range(
            of: "^\(words)(?:[^\\s@/:]+@)?(?:jdbc:)?[a-z][a-z0-9+.-]*://", options: [.regularExpression, .caseInsensitive])
        let start = scheme.map(\.upperBound).flatMap { $0 <= at ? $0 : nil } ?? shown.startIndex
        guard let colon = shown[start..<at].firstIndex(of: ":") else { return shown }
        let password = shown.index(after: colon)..<at
        if !password.isEmpty { shown.replaceSubrange(password, with: passwordMark) }
        return shown
    }

    /// `name`, the name of a connection, with a mark in place of what can be a
    /// password. Without a URL in it that is what stands between a colon and an
    /// `@` in one word, as in `ann:password@db.example`; other words stay.
    public static func nameWithoutPassword(_ name: String) -> String {
        guard !name.contains("://") else { return withoutPassword(name) }
        return name.replacingOccurrences(
            of: "(?<!\\S)([^\\s:]*:)\\S+(@[^\\s@]+)", with: "$1\(passwordMark)$2", options: .regularExpression)
    }

    private static let passwordMark = "••••••"

    /// Does not repeat what was written, which can hold a password.
    public static var refusal: String {
        String(
            localized: "Write only the name or the address of the server as the host, without a user, a password, a path or spaces.",
            bundle: driverKitModuleBundle
        )
    }
}

extension DriverError {
    public static var sshHostNotAllowed: DriverError {
        .connectionFailed(String(
            localized: "The SSH host of this connection, or of one of its jump hosts, is no name or address of a server, so nothing was sent. Edit the connection. \(ServerAddressRule.refusal)",
            bundle: driverKitModuleBundle
        ))
    }

    /// The list of trusted SSH servers at `path` is there and cannot be read,
    /// so nobody can say whether the key of a server is the trusted one.
    public static func trustedServersUnreadable(path: String) -> DriverError {
        .connectionFailed(String(
            localized: "BerryDB cannot read its list of trusted SSH servers, so it did not connect. The file is \(path). Check that you may read and write it, or restore it from a backup. If you move it away, BerryDB starts a new list and asks about the key of each server again.",
            bundle: driverKitModuleBundle
        ))
    }

    public static func trustedServersNotSaved(path: String, reason: String) -> DriverError {
        .connectionFailed(String(
            localized: "BerryDB could not save its list of trusted SSH servers, so nothing in it changed. The file is \(path). Check that you may write to it and that the disk has space, then try again. \(reason)",
            bundle: driverKitModuleBundle
        ))
    }
}
