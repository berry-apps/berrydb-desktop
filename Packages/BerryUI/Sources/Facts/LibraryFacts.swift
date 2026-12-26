import BerryDataSourceKit
import BerryDriverKit
import BerryStore
import Foundation

extension TabFacts {
    /// The list of past queries, the newest first.
    init(history: [QueryHistoryEntry], hasMore: Bool, _ reader: TabReader) {
        var lines = ["The query history of this connection. \(Kind.query.count(history.count)) are listed" + (hasMore ? ", and there are older ones." : ".")]
        if history.isEmpty { lines = ["The query history of this connection. No query is listed."] }
        self.init(lines, history.map { entry in
            Entry(.query, nil) {
                var head = "\(Self.time(entry.startedAt)), \(entry.status), \(entry.durationMS) ms"
                if let rows = entry.rowCount { head += ", \(Kind.row.count(rows))" }
                var text = head + "\n  " + reader.own(entry.sql)
                if let error = entry.errorMessage { text += "\n  error: \(reader.error(error, of: entry.sql))" }
                return text
            }
        })
    }

    init(savedQueries: [SavedQuery], _ reader: TabReader) {
        self.init(["The saved queries: \(savedQueries.count). Those without a connection of their own can be used on any."], savedQueries.map { query in
            Entry(.query, nil) {
                let folder = query.folder.map { " in the folder \(reader.words($0))" } ?? ""
                return "Saved query \(reader.words(query.name))\(folder)" + (query.profileID == nil ? ", for any connection" : "")
                    + "\n  " + reader.own(query.sql)
            }
        })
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

    /// The accounts of an SQL server, by the columns every driver names
    /// alike. No driver lists a password or its hash, and only these columns
    /// are read.
    init(users buffer: ResultBuffer, _ reader: TabReader) {
        var lines = ["The users of the server."]
        guard reader.keepsOwnText else {
            self.init(lines + ["Their names are kept back."])
            return
        }
        if case .running = buffer.state, buffer.rowCount == 0 {
            self.init(lines + ["Nothing is loaded yet."])
            return
        }
        lines += Self.state(of: buffer, reader, statement: nil)
        let wanted = [("host", "host"), ("superuser", "superuser"), ("can_login", "can log in")]
        func column(_ name: String) -> Int? { buffer.columns.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
        let details = wanted.compactMap { key, label in column(key).map { (index: $0, label: label) } }
        guard let user = column("user") else {
            self.init(lines)
            return
        }
        self.init(lines, buffer.rows.map { row in
            let account = row.indices.contains(user) ? row[user].displayString ?? "" : ""
            return Entry(.user, account) {
                let parts = details.compactMap { detail -> String? in
                    guard row.indices.contains(detail.index), let value = row[detail.index].displayString else { return nil }
                    return "\(detail.label): \(Self.name(value))"
                }
                return (["User \(Self.name(account))"] + parts).joined(separator: ", ")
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
        self.init(lines, accounts.list.map { account in
            Entry(.user, account.username) {
                "User \(Self.name(account.username)), roles: " + (account.roles.isEmpty ? "none" : Self.names(account.roles))
            }
        })
    }
}

extension TabFacts.Kind {
    static let artifact = Self("artifact")
    static let backup = Self("backup")
    static let user = Self("user")
}
