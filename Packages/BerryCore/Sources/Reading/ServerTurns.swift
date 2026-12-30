import BerryDriverKit
import Foundation

/// Lets one statement at a time read the rows of a server, for the whole app:
/// two windows, two databases or two saved connections that lead to the same
/// server wait for each other. Another copy of the app does not take part.
///
/// A turn is for one statement and not for a reading of many, so that a short
/// one comes between two parts of a long one.
actor ServerTurns {
    static let shared = ServerTurns()

    private struct Line {
        let turn = ConnectionTurn()
        /// Who has the turn or waits for it.
        var callers = 0
    }

    private var lines: [ServerPlace: Line] = [:]

    /// Runs `work` alone on `server`, in the order of the calls. The turn is
    /// given back when `work` returns, so `work` has to return also when the
    /// server does not answer. A caller that is cancelled while it waits
    /// leaves the line.
    ///
    /// `onWait` is told true when someone else has the turn, and false once it
    /// is the caller's. It is not called when nobody has to be waited for.
    func take<Value: Sendable>(
        on server: ServerPlace, _ work: @Sendable () async throws -> Value, onWait: @Sendable (Bool) -> Void = { _ in }
    ) async throws -> Value {
        let turn = enter(server)
        defer { leave(server) }
        let waits = waiting(on: server) > 0
        if waits { onWait(true) }
        try await turn.takeWhileWanted()
        defer { turn.give() }
        try Task.checkCancellation()
        if waits { onWait(false) }
        return try await work()
    }

    /// How many wait behind the one that has the turn.
    func waiting(on server: ServerPlace) -> Int { max(0, (lines[server]?.callers ?? 0) - 1) }

    /// The servers that someone reads from or waits for.
    var serversInUse: Int { lines.count }

    private func enter(_ server: ServerPlace) -> ConnectionTurn {
        lines[server, default: Line()].callers += 1
        return lines[server, default: Line()].turn
    }

    private func leave(_ server: ServerPlace) {
        guard let callers = lines[server]?.callers, callers > 1 else {
            lines[server] = nil
            return
        }
        lines[server]?.callers = callers - 1
    }
}

/// The server that a connection leads to, whichever database and user it has:
/// a host with a port, or a file of SQLite.
///
/// Taken from the settings and not from what the driver dials, which through
/// an SSH tunnel is a port of this Mac. A host such as `localhost` is then the
/// SSH server itself. `ConnectionProfile.placeFingerprint(database:)` has the
/// same rule for a saved connection, but counts the database, which is of no
/// matter here.
///
/// Two names of one server count as two servers, and so do a server and a
/// pooler in front of it. What an SSH server is called in the SSH
/// configuration file is a name too. The port of the SSH server does not
/// count: at worst two servers behind it wait for each other.
struct ServerPlace: Hashable, Sendable {
    private let host: String
    private let port: Int?

    init(_ session: Session) { self.init(session.config) }

    init(_ config: ConnectionConfig) {
        if config.driver == .sqlite {
            host = URL(fileURLWithPath: config.filePath ?? "").resolvingSymlinksInPath().path
            port = nil
            return
        }
        var name = config.host ?? ""
        var port = config.port ?? config.driver.defaultPort
        // The only driver that takes a URL.
        if config.driver == .libsql, let endpoint = ConnectionConfig.parseLibSQLEndpoint(
            host: config.host, port: config.port, tlsMode: config.tlsMode
        ) {
            (name, port) = (endpoint.host, endpoint.port)
        }
        name = Self.plain(name)
        if name.isEmpty || ConnectionConfig.isThisMac(name) {
            name = "localhost"
            if let ssh = config.ssh {
                let server = Self.plain(ssh.host.isEmpty ? ssh.configHost ?? "" : ssh.host)
                if !server.isEmpty, !ConnectionConfig.isThisMac(server) { name = server }
            }
        }
        host = name
        self.port = port
    }

    private static func plain(_ host: String) -> String {
        ConnectionConfig.unbracketed(host.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
    }
}
