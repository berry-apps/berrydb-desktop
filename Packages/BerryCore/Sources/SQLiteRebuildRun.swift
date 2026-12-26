import BerryDriverKit
import Foundation

/// Why a table of a SQLite file was not made again. The table is as it was.
public enum TableRebuildError: LocalizedError, Sendable, Equatable {
    /// The settings that keep other tables out of it change nothing while a
    /// transaction is open (https://www.sqlite.org/pragma.html#pragma_foreign_keys).
    case transactionOpen
    /// The connection did not take this setting.
    case settingIgnored(String)
    /// Another program or connection writes to the file.
    case fileLocked
    /// Rows hold NULL in a column that is to refuse it.
    case nullValues(column: String, table: String)
    /// The copy does not have as many rows as the table.
    case rowsMissing(table: String, before: Int64, after: Int64)
    /// Rows of `table` would refer to rows of `parent` that are not there.
    case brokenKey(table: String, parent: String, rows: Int64)

    public var errorDescription: String? {
        switch self {
        case .transactionOpen: "A transaction is open. Commit it or roll it back first."
        case .settingIgnored(let name): "SQLite did not take the setting \(name), so nothing was changed."
        case .fileLocked: "Another program is using the file, so nothing was changed."
        case .nullValues(let column, let table): "Rows of \"\(table)\" have no value in \"\(column)\", so nothing was changed."
        case .rowsMissing(let table, let before, let after):
            "The copy of \"\(table)\" has \(after) rows instead of \(before), so nothing was changed."
        case .brokenKey(let table, let parent, let rows):
            "\(rows) rows of \"\(table)\" would refer to rows that \"\(parent)\" does not have, so nothing was changed."
        }
    }
}

/// Runs a plan that makes a table of a SQLite file again, in the order SQLite
/// describes (https://www.sqlite.org/lang_altertable.html#otheralter): the two
/// settings, one transaction with everything else, and the settings back.
struct SQLiteRebuildRun {
    let session: Session
    let planned: [PlannedStatement]
    let approval: WriteAuthorization
    /// Throws when a table is no longer the one the plan was made from. Runs
    /// inside the transaction, when nobody else can change the file.
    let check: @Sendable () async throws -> Void
    /// Gets the position of the statement about to run.
    let onStep: (@Sendable (Int) async -> Void)?

    private struct Settings {
        /// Nil when this SQLite has no such setting.
        var foreignKeys: Bool?
        var legacyRename: Bool?
    }

    func run() async throws -> Int {
        // Nothing else may use the connection while its settings differ.
        try await session.alone(for: .schemaChange) { try await runAlone() }
    }

    private func runAlone() async throws -> Int {
        switch await session.serverTransactionState() {
        case .none: break
        case .open: throw TableRebuildError.transactionOpen
        case .unknown: throw DriverError.notConnected
        }
        let before = Settings(foreignKeys: try await isOn("foreign_keys"), legacyRename: try await isOn("legacy_alter_table"))
        do {
            try await set("foreign_keys", false)
            try await set("legacy_alter_table", true)
            try await runTransaction()
        } catch {
            await restore(before)
            throw Self.isBusy(error) ? TableRebuildError.fileLocked : error
        }
        await restore(before)
        return planned.count
    }

    /// The rows are copied and compared and the keys are looked at before
    /// anything is permanent.
    private func runTransaction() async throws {
        var options = TransactionScope.Options(changesSchema: true, authorization: approval, work: .schemaChange)
        // Takes the file for writing at once, so that a program that writes to
        // it stops the change here and not half-way
        // (https://www.sqlite.org/lang_transaction.html).
        options.begin = "BEGIN IMMEDIATE"
        let tables = checkedTables
        _ = try await TransactionScope.run(on: session, options: options) { runner -> (Bool, TransactionScope.End) in
            try await check()
            var broken: [String: [Key: Int64]] = [:]
            for table in tables {
                do {
                    broken[table] = try await brokenKeys(of: table)
                } catch DriverError.queryFailed {
                    // A key whose parent columns are not unique cannot be
                    // checked, and this change can be the one that repairs it.
                }
            }
            var areKeysCompared = false
            for (place, statement) in planned.enumerated() where !Self.isSetting(statement.sql) {
                await onStep?(place)
                if statement.sql.hasPrefix(TableRebuild.checksKeys) {
                    // The answer is compared with the one from before.
                    if !areKeysCompared { try await compareKeys(of: tables, with: broken) }
                    areKeysCompared = true
                    continue
                }
                try await runner.run(statement.sql)
                if statement.sql.hasPrefix(TableRebuild.copies) { try await compareRows(after: statement) }
            }
            return (true, .commit)
        }
    }

    /// Does nothing in a transaction, or comes before it.
    private static func isSetting(_ sql: String) -> Bool { sql == TableRebuild.leavesReferences || sql == TableRebuild.leavesNames }

    // MARK: Settings

    /// Asked on the connection itself: what is set here is put back in the
    /// same run and is no setting of the user's.
    private func isOn(_ name: String) async throws -> Bool? {
        try await rows("PRAGMA \(name)").first?.first.map { $0 == .int(1) }
    }

    /// Sends a setting and reads it back, because SQLite says nothing about
    /// one it did not take (https://www.sqlite.org/pragma.html).
    private func set(_ name: String, _ isOn: Bool) async throws {
        _ = try await rows("PRAGMA \(name) = \(isOn ? "ON" : "OFF")")
        guard try await self.isOn(name) == isOn else { throw TableRebuildError.settingIgnored(name) }
    }

    /// In a task of its own: a run that was cancelled has to put them back
    /// too.
    private func restore(_ settings: Settings) async {
        await Task {
            if let isOn = settings.foreignKeys { try? await set("foreign_keys", isOn) }
            if let isOn = settings.legacyRename { try? await set("legacy_alter_table", isOn) }
        }.value
    }

    private func rows(_ sql: String) async throws -> [[BerryValue]] {
        var all: [[BerryValue]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let rows) = event { all += rows }
        }
        // The stream of a cancelled task ends without an error.
        try Task.checkCancellation()
        return all
    }

    /// SQLITE_BUSY (https://www.sqlite.org/rescode.html#busy).
    private static func isBusy(_ error: any Error) -> Bool {
        guard case DriverError.queryFailed(_, let code?, _) = error else { return false }
        // The lower byte, in case the driver reports extended codes.
        return code & 0xFF == 5
    }

    // MARK: Checks

    private var checkedTables: [String] {
        var names: [String] = []
        for case .rebuildTable(let table, let rebuild) in planned.flatMap(\.changes) {
            names += rebuild.checkedTables(beside: table).filter { !names.contains($0) }
        }
        return names
    }

    private func compareRows(after statement: PlannedStatement) async throws {
        guard case .rebuildTable(let table, let rebuild)? = statement.changes.first else { return }
        let old = session.dialect.quoteIdentifier(table.name)
        let new = session.dialect.quoteIdentifier(rebuild.source.temporaryName)
        let counts = try await rows("SELECT (SELECT count(*) FROM \(old)), (SELECT count(*) FROM \(new))").first ?? []
        guard counts.count == 2, case .int(let before) = counts[0], case .int(let after) = counts[1], before == after else {
            throw TableRebuildError.rowsMissing(table: table.name, before: counts.first?.wholeNumber ?? 0, after: counts.last?.wholeNumber ?? 0)
        }
    }

    private struct Key: Hashable {
        let parent: String
        let columns: String
    }

    /// Throws for the first key with more broken rows than it had in
    /// `before`, which has no entry for a table that could not be checked.
    private func compareKeys(of tables: [String], with before: [String: [Key: Int64]]) async throws {
        for table in tables {
            let left: [Key: Int64]
            do {
                left = try await brokenKeys(of: table)
            } catch DriverError.queryFailed where before[table] == nil {
                continue
            }
            for (key, rows) in left where rows > before[table]?[key] ?? 0 {
                throw TableRebuildError.brokenKey(table: table, parent: key.parent, rows: rows)
            }
        }
    }

    /// The rows whose foreign key leads nowhere, by the key. A file can have
    /// some, since SQLite looks only where the connection asks for it, and
    /// those are not the fault of the change.
    private func brokenKeys(of table: String) async throws -> [Key: Int64] {
        let name = session.dialect.stringLiteral(table)
        let sql = """
            SELECT c."parent", (
                SELECT group_concat(k."from" || '>' || coalesce(k."to", ''), ',') FROM pragma_foreign_key_list(\(name)) k WHERE k.id = c.fkid
            ), count(*)
            FROM pragma_foreign_key_check(\(name)) c GROUP BY 1, 2
            """
        var found: [Key: Int64] = [:]
        for row in try await rows(sql) where row.count == 3 {
            let key = Key(parent: row[0].displayString ?? "", columns: row[1].displayString ?? "")
            found[key] = row[2].wholeNumber
        }
        return found
    }
}

extension BerryValue {
    fileprivate var wholeNumber: Int64? { if case .int(let value) = self { value } else { nil } }
}

// MARK: - Rows that hold NULL

extension TableAlteration {
    /// SQLite names the column of the copy in its own error, or none at all
    /// for a column changed in place, and numbers a row by itself when the
    /// NULL is in an `INTEGER PRIMARY KEY`. So the rows are asked first.
    static func refuseNulls(for planned: [PlannedStatement], on session: Session) async throws {
        let changes = planned.flatMap(\.changes)
        let later = NamesBefore(changes)
        let copying = NamesBefore.copying(changes)
        var asked: Set<ChangedName> = []
        for change in changes {
            var columns: [SchemaChange] = [change]
            var names = later
            if case .rebuildTable(_, let rebuild) = change { (columns, names) = (rebuild.changes, copying) }
            for case .alterColumn(let ref, let old, let new) in columns where old.isNullable && !new.isNullable {
                guard let table = names.table(ref) else { continue }
                let column = names.renames(of: ref)[new.name] ?? new.name
                guard asked.insert(ChangedName(table: table, column: column)).inserted else { continue }
                let sql = "SELECT 1 FROM \(session.dialect.quoteIdentifier(table.name)) WHERE \(session.dialect.quoteIdentifier(column)) IS NULL LIMIT 1"
                for try await event in session.connection.execute(sql) {
                    if case .rows(let rows) = event, !rows.isEmpty {
                        throw TableRebuildError.nullValues(column: column, table: table.name)
                    }
                }
            }
        }
    }
}
