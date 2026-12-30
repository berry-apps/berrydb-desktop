import BerryAI
import BerryDataSourceKit
import BerryDriverKit
import BerryStore
import Foundation

extension TabFacts {
    /// The list of past queries, the newest first.
    /// - Parameter ofOthers: How many of the list ran on other connections.
    ///   They are not in `history`.
    init(history: [QueryHistoryEntry], ofOthers: Int = 0, hasMore: Bool, _ reader: TabReader) {
        let takesSQL = if case .sql = reader.language { true } else { false }
        let statements = history.filter { takesSQL && !StoredRequest.isOne($0.sql) }
        var lines = ["The query history of this connection. \(Kind.query.count(history.count)) are listed" + (hasMore ? ", and there are older ones." : ".")]
        if history.isEmpty { lines = ["The query history of this connection. No query is listed."] }
        if statements.count < history.count { lines.append(StoredRequest.note(history.count - statements.count)) }
        if ofOthers > 0 { lines.append("The list also shows \(Kind.query.count(ofOthers)) of other connections or earlier sessions, which are not given.") }
        self.init(lines, statements.map { entry in
            Entry(.query, nil) {
                var head = "\(Self.time(entry.startedAt)), \(entry.status), \(entry.durationMS) ms"
                if let rows = entry.rowCount { head += ", \(Kind.row.count(rows))" }
                var text = head + "\n  " + reader.own(entry.sql)
                if let error = entry.errorMessage { text += "\n  error: \(reader.error(error, of: entry.sql))" }
                return text
            }
        })
    }

    /// - Parameter driver: That of the connection a query was saved for, nil
    ///   when it was saved for any or for one that was deleted.
    init(savedQueries: [SavedQuery], driver: (SavedQuery) -> DriverID?, _ reader: TabReader) {
        self.init(["The saved queries: \(savedQueries.count). Those without a connection of their own can be used on any."], savedQueries.map { query in
            let writtenFor = driver(query)
            return Entry(.query, nil) {
                let folder = query.folder.map { " in the folder \(reader.words($0))" } ?? ""
                let origin = query.profileID == nil ? ", for any connection" : writtenFor == nil ? ", from a deleted connection" : ""
                return "Saved query \(reader.words(query.name))\(folder)" + origin
                    + "\n  " + Self.text(of: query, for: writtenFor, reader)
            }
        })
    }

    /// The text goes through the reader of the open connection, which finds
    /// passwords in the SQL of that one. So a text that can be in another
    /// language is left out.
    private static func text(of query: SavedQuery, for driver: DriverID?, _ reader: TabReader) -> String {
        guard case .sql(let open) = reader.language, !StoredRequest.isOne(query.sql) else { return "(its text is left out: it is no SQL)" }
        guard let driver, driver == open else {
            return "(its text is left out: it is for any connection, so nothing tells the language it is in)"
        }
        return reader.own(query.sql)
    }

    /// Titles only: opened again, an artifact is a tab of its own that can be
    /// read.
    init(artifacts: [Artifact], _ reader: TabReader) {
        self.init(["The saved artifacts: \(artifacts.count). Each is a tab that was kept. Open one to read what is in it."], artifacts.map { artifact in
            Entry(.artifact, nil) { "Artifact \(reader.words(artifact.title)), of the kind \(artifact.kind.rawValue)" }
        })
    }

    /// The names of the files and not where they are, which can name a
    /// person.
    init(backups: [BackupFile]) {
        self.init(["The backups of this connection in the folder of the app: \(backups.count)."], backups.map { backup in
            Entry(.backup, backup.name) { "Backup \(Self.name(backup.name)), last changed \(Self.time(backup.modified))" }
        })
    }

    // MARK: Users

    /// The accounts of an SQL server. The host a user may connect from is left
    /// out: it is an address or a name in somebody's network.
    init(users: DatabaseUsersModel, _ reader: TabReader) {
        var lines = ["The users of the server."]
        guard reader.keepsOwnText else {
            self.init(lines + ["Their names are kept back."])
            return
        }
        if let failure = users.loadError { lines.append("The list could not be read: \(reader.error(failure))") }
        guard let all = users.listing?.accounts else {
            if users.loadError == nil { lines.append("Nothing is loaded yet.") }
            self.init(lines)
            return
        }
        if users.isLoading { lines.append("The list is being read again.") }
        let shown = users.showsSystemAccounts ? all : all.filter { !$0.isSystem }
        if shown.count < all.count {
            lines.append("\(Kind.user.count(all.count - shown.count)) the server made for itself are hidden in the tab and left out here.")
        }
        lines.append("What each may read and change is not given here, nor the host a user connects from.")
        self.init(lines, shown.map { account in
            Entry(.user, account.name.name) {
                var parts = ["\(account.kind == .role ? "Role" : "User") \(Self.name(account.name.name))"]
                if let database = account.name.database { parts.append("in the database \(Self.name(database))") }
                parts.append("superuser: \(account.isAdministrator ? "yes" : "no")")
                parts.append("can log in: \(account.hasHiddenLogin ? "not checked" : account.canSignIn ? "yes" : "no")")
                return parts.joined(separator: ", ")
            }
        })
    }

    init(accounts: ToolScreens.Accounts?, _ reader: TabReader) {
        var lines = ["The users of the server."]
        guard let accounts else {
            self.init(lines + ["Nothing is loaded yet."])
            return
        }
        guard reader.keepsOwnText else {
            self.init(lines + ["Their names are kept back."])
            return
        }
        if let failure = accounts.failure { lines.append("The list could not be read: \(reader.error(failure))") }
        lines.append("Their roles are not given here.")
        self.init(lines, accounts.list.map { account in Entry(.user, account.username) { "User \(Self.name(account.username))" } })
    }
}

extension TabFacts.Kind {
    static let artifact = Self("artifact")
    static let backup = Self("backup")
    static let user = Self("user")
}
