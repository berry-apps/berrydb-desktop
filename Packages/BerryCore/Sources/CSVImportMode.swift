import BerryDriverKit
import Foundation
import os

extension CSVImporter {
    /// What an import does with the rows that are in the table already.
    public enum Mode: Sendable, Equatable {
        /// Leaves them alone and adds every row of the file.
        case add
        /// Sets the mapped columns of the rows that have the same `key` as one
        /// of the file, and adds the others.
        case update(key: [String])
        /// Leaves the rows with such a key alone and adds the others.
        case skip(key: [String])
        /// Deletes every row and adds those of the file.
        case replace
        /// Makes the table first.
        case create(TableDesign)

        /// The columns whose values tell which rows belong together.
        public var key: [String]? {
            switch self {
            case .update(let key), .skip(let key): key
            case .add, .replace, .create: nil
            }
        }
    }

    /// What became of the rows by an import that does more than add them. A
    /// number is nil where the mode has none.
    public struct Changes: Sendable, Equatable {
        public var updated: Int?
        public var skipped: Int?
        /// Rows that were in the table before.
        public var removed: Int?
        /// Rows of the file that the server neither added nor updated without
        /// an error, as a trigger can make it.
        public var leftOut = 0
        /// False when the server did not say how many rows it added, updated
        /// or removed.
        public var isCounted = true
    }

    /// A row without a value in a key column, which no row of the table can
    /// be compared with. A unique constraint takes any number of them.
    public struct MissingKeyValue: LocalizedError, Equatable {
        /// The line its row starts on.
        public let line: Int
        public let column: String

        public var errorDescription: String? { "Line \(line): the key column \"\(column)\" has no value." }
    }

    /// The import ended early after the server had saved the new table, which
    /// is still there.
    public struct CreatedTableStays: LocalizedError {
        public let cause: any Error
        /// False when nothing says whether the server made the table.
        public var isCertain = true

        public var errorDescription: String? { cause.localizedDescription }
    }

    /// The table or the engine keeps rows that a rollback should take out, or
    /// put back.
    public struct ModeNeedsTransactions: LocalizedError, Equatable {
        public var errorDescription: String? { "This table cannot undo an import, so rows can only be added to it." }
    }

    /// A row that was going to be updated is gone.
    public struct TableChangedDuringImport: LocalizedError, Equatable {
        public var errorDescription: String? { "Another session changed the table during the import." }
    }
}

/// A table whose rows change when all rows of another one are deleted.
public struct DependentTable: Sendable, Hashable {
    public enum Effect: Sendable, Hashable {
        /// `ON DELETE CASCADE`, also by way of a table in between.
        case deletesRows
        /// `ON DELETE SET NULL` or `SET DEFAULT`.
        case clearsReference
    }

    public let table: TableRef
    public let effect: Effect

    public init(table: TableRef, effect: Effect) {
        self.table = table
        self.effect = effect
    }

    /// Every table that deleting all rows of `table` reaches. `keys` answers
    /// the foreign keys that refer to a table. Nil when one of them does not
    /// say what it does.
    static func all(
        of table: TableRef, keys: (TableRef) async throws -> [ForeignKeyConstraint]
    ) async rethrows -> [DependentTable]? {
        var found: [DependentTable] = []
        var emptied = [TableRef(database: table.database, name: table.name)]
        var next = 0
        while next < emptied.count {
            let parent = emptied[next]
            next += 1
            for key in try await keys(parent) where key.target == parent && key.isEnforced != false {
                guard let action = key.onDelete else { return nil }
                switch action {
                case .noAction, .restrict:
                    continue
                case .cascade:
                    guard !emptied.contains(key.source) else { continue }
                    emptied.append(key.source)
                    found.removeAll { $0.table == key.source }
                    found.append(DependentTable(table: key.source, effect: .deletesRows))
                case .setNull, .setDefault:
                    guard !emptied.contains(key.source), !found.contains(where: { $0.table == key.source }) else { continue }
                    found.append(DependentTable(table: key.source, effect: .clearsReference))
                }
            }
        }
        return found
    }
}

/// The statements that compare the rows of a file with those of a table on
/// the server, by way of a temporary table that the rows are loaded into.
///
/// The engines' own statements for this are not used, because none of them
/// says how many rows it updated or finds two rows of the file with one key
/// in different batches, and they differ where it matters. MySQL's `ON
/// DUPLICATE KEY UPDATE` updates by any unique key of the table, not by a
/// chosen one
/// (https://dev.mysql.com/doc/refman/8.4/en/insert-on-duplicate.html).
/// PostgreSQL's `ON CONFLICT` refuses a row without a value for a `NOT NULL`
/// column before it looks for the row to update (checked on a server by
/// `PostgresCSVImportModeTests`). SQL Server's `MERGE` needs a table hint to be
/// safe beside another session
/// (https://learn.microsoft.com/en-us/sql/t-sql/statements/merge-transact-sql#concurrency-considerations-for-merge).
///
/// The server compares the keys, with the types and collations of the table.
struct CSVImportStaging: Sendable {
    let table: TableRef
    let key: [String]
    let columns: [String]
    let updates: Bool
    let driver: DriverID
    let dialect: any SQLDialect
    /// Of the temporary table. A user's open transaction can hold the one of
    /// another import, so each has a name of its own.
    let staged: TableRef
    /// What the columns of the key are compared by where the server would not
    /// do it by itself, written as an identifier.
    var collations: [String: String] = [:]

    private static let line = "berrydb_line"
    /// 1 for a row whose key is in the table.
    private static let known = "berrydb_known"
    static let ownColumns = [line, known]

    /// Nil on an engine that such an import is not for.
    init?(table: TableRef, mapping: [CSVImporter.ColumnMapping], mode: CSVImporter.Mode, session: Session) {
        guard let key = mode.key, session.supportsTransactions else { return nil }
        self.table = table
        self.key = key
        columns = mapping.map(\.tableColumn)
        updates = if case .update = mode { true } else { false }
        driver = session.config.driver
        dialect = session.dialect
        let name = "berrydb_import_" + UUID().uuidString.prefix(8).lowercased()
        staged = TableRef(name: driver == .sqlserver ? "#" + name : name)
    }

    /// The columns an update sets: the key stays as the table has it.
    private var updated: [String] { columns.filter { !key.contains($0) } }

    private func name(_ column: String) -> String { dialect.quoteIdentifier(column) }
    private var stage: String { dialect.qualifiedName(of: staged) }
    private var target: String { dialect.qualifiedName(of: table) }
    private var columnList: String { columns.map(name).joined(separator: ", ") }

    // MARK: The temporary table

    /// What makes it, with the types of the table's columns. MySQL keeps it
    /// after a rollback, so there one of an earlier attempt goes first.
    var preparation: [String] {
        let line = name(Self.line), known = name(Self.known)
        let empty = "SELECT CAST(0 AS BIGINT) AS \(line), 0 AS \(known), \(columnList) FROM \(target) WHERE 1 = 0"
        switch driver {
        case .sqlserver:
            // The second SELECT keeps an identity column from being one here,
            // where it would refuse the values of the file
            // (https://learn.microsoft.com/en-us/sql/t-sql/queries/select-into-clause-transact-sql).
            return [
                "SELECT CAST(0 AS BIGINT) AS \(line), 0 AS \(known), \(columnList) INTO \(stage) FROM \(target) WHERE 1 = 0"
                    + " UNION ALL " + empty,
            ]
        case .mysql:
            // A server can be set to refuse a table without a primary key
            // (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_sql_require_primary_key).
            return [
                dropping,
                "CREATE TEMPORARY TABLE \(stage) (\(line) BIGINT NOT NULL PRIMARY KEY, \(known) INT NOT NULL)"
                    + " AS SELECT 0 AS \(line), 0 AS \(known), \(columnList) FROM \(target) WHERE 1 = 0",
            ]
        case .libsql:
            // Its server takes no temporary table. The transaction keeps this
            // one from every other connection.
            return ["CREATE TABLE \(stage) AS \(empty)"]
        default:
            return ["CREATE TEMPORARY TABLE \(stage) AS \(empty)"]
        }
    }

    /// A plain `DROP TABLE` would commit on MySQL
    /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
    var dropping: String { driver == .mysql ? "DROP TEMPORARY TABLE IF EXISTS \(stage)" : "DROP TABLE \(stage)" }

    /// Whether a rollback leaves the temporary table.
    var outlivesRollback: Bool { driver == .mysql }

    // MARK: Comparing

    /// The collation of each column in each unique index, and whether two texts
    /// are equal by it only if their bytes are. An index can have another one
    /// than its column
    /// (https://www.sqlite.org/lang_createindex.html#collations,
    /// https://www.postgresql.org/docs/current/indexes-collations.html), and
    /// SQLite's `CREATE TABLE … AS` does not copy that of the column either
    /// (https://www.sqlite.org/lang_createtable.html#create_table_as_select_statements).
    /// Nil on the engines whose indexes compare as their columns do.
    var collationsQuery: String? {
        switch driver {
        case .sqlite, .libsql:
            """
            SELECT i.name, c.name, '"' || replace(c.coll, '"', '""') || '"', upper(c.coll) = 'BINARY' \
            FROM pragma_index_list(\(dialect.stringLiteral(table.name))) i, pragma_index_xinfo(i.name) c \
            WHERE i."unique" = 1 AND i.partial = 0 AND c.key = 1
            """
        case .postgres:
            // Before version 12 every collation compared the bytes, and the
            // catalog has no column that says so.
            """
            SELECT i.indexrelid::text, a.attname::text, quote_ident(n.nspname) || '.' || quote_ident(c.collname), \
            CASE WHEN to_jsonb(c) ->> 'collisdeterministic' = 'false' THEN 0 ELSE 1 END::bigint \
            FROM pg_index i CROSS JOIN LATERAL unnest(i.indkey::int2[], i.indcollation::oid[]) WITH ORDINALITY k(attnum, coll, place) \
            LEFT JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum \
            LEFT JOIN pg_collation c ON c.oid = k.coll LEFT JOIN pg_namespace n ON n.oid = c.collnamespace \
            WHERE i.indrelid = \(dialect.stringLiteral(target))::regclass AND i.indisunique AND i.indisvalid \
            AND i.indpred IS NULL AND k.place <= i.indnkeyatts
            """
        default:
            nil
        }
    }

    /// The collations of the unique index over the columns of the key. When
    /// there are several, the strictest: a row that it finds has the same key
    /// by the others too. Of equally strict ones the first by name, so that
    /// every import compares alike. `rows` answer `collationsQuery`.
    static func indexCollations(over key: [String], from rows: [[BerryValue]]) -> [String: String] {
        struct Index {
            var collations: [String: String?] = [:]
            var exactCount = 0
        }
        var indexes: [String: Index] = [:]
        for row in rows where row.count == 4 {
            // An expression in an index has no name, and makes it one over
            // other values than the key.
            guard let index = row[0].displayString else { continue }
            let column = row[1].displayString ?? ""
            indexes[index, default: Index()].collations.updateValue(row[2].displayString, forKey: column)
            if case .int(1) = row[3] { indexes[index]?.exactCount += 1 }
        }
        let byName: [Index] = indexes.sorted { $0.key < $1.key }.map(\.value)
        let fitting: [Index] = byName.filter { Set($0.collations.keys) == Set(key) }
        guard let most = fitting.map(\.exactCount).max(), let strictest = fitting.first(where: { $0.exactCount == most }) else {
            return [:]
        }
        return strictest.collations.compactMapValues { $0 }
    }

    private func collated(_ column: String, _ expression: String) -> String {
        collations[column].map { "\(expression) COLLATE \($0)" } ?? expression
    }

    /// Answers the first and the last line of the first key that the file has
    /// more than once, and nothing without one.
    var duplicatesQuery: String {
        let compared = key.map { collated($0, name($0)) }
        let line = name(Self.line)
        return "SELECT MIN(\(line)), MAX(\(line)) FROM \(stage) GROUP BY \(compared.joined(separator: ", "))"
            + " HAVING COUNT(*) > 1 ORDER BY 1 \(dialect.limitClause(1))"
    }

    private static let row = "berrydb_row"

    /// The table's own column comes first: without a collation for the key
    /// SQLite takes that of the column
    /// (https://www.sqlite.org/datatype3.html#assigning_collating_sequences_from_sql).
    private var isSameKey: String {
        key.map { "\(Self.row).\(name($0)) = " + collated($0, "\(stage).\(name($0))") }.joined(separator: " AND ")
    }

    var marking: String {
        "UPDATE \(stage) SET \(name(Self.known)) = 1 WHERE EXISTS (SELECT 1 FROM \(target) AS \(Self.row) WHERE \(isSameKey))"
    }

    var knownCountQuery: String { "SELECT COUNT(*) FROM \(stage) WHERE \(name(Self.known)) = 1" }

    /// Counts the marked rows whose row of the table is gone.
    var goneCountQuery: String {
        "SELECT COUNT(*) FROM \(stage) WHERE \(name(Self.known)) = 1"
            + " AND NOT EXISTS (SELECT 1 FROM \(target) AS \(Self.row) WHERE \(isSameKey))"
    }

    // MARK: Writing

    /// Adds the rows whose key is not in the table, of `lines` alone if given.
    func insertion(_ lines: ClosedRange<Int>? = nil) -> String {
        "INSERT INTO \(target) (\(columnList)) SELECT \(columnList) FROM \(stage)"
            + " WHERE \(condition(known: 0, lines)) ORDER BY \(name(Self.line))"
    }

    /// Nil when nothing is to be updated.
    var update: (@Sendable (ClosedRange<Int>?) -> String)? {
        guard updates, !updated.isEmpty else { return nil }
        return { lines in updating(lines) }
    }

    private func updating(_ lines: ClosedRange<Int>?) -> String {
        let row = Self.row, isMatched = condition(known: 1, lines)
        func assignments(to prefix: String) -> String {
            updated.map { "\(prefix)\(name($0)) = \(stage).\(name($0))" }.joined(separator: ", ")
        }
        switch driver {
        case .mysql:
            return "UPDATE \(target) AS \(row) JOIN \(stage) ON \(isSameKey)"
                + " SET \(assignments(to: row + ".")) WHERE \(isMatched)"
        case .sqlserver:
            return "UPDATE \(row) SET \(assignments(to: "")) FROM \(target) AS \(row) JOIN \(stage) ON \(isSameKey) WHERE \(isMatched)"
        default:
            return "UPDATE \(target) AS \(row) SET \(assignments(to: "")) FROM \(stage) WHERE \(isSameKey) AND \(isMatched)"
        }
    }

    private func condition(known: Int, _ lines: ClosedRange<Int>?) -> String {
        let isKnown = "\(stage).\(name(Self.known)) = \(known)"
        guard let lines else { return isKnown }
        return isKnown + " AND \(stage).\(name(Self.line)) BETWEEN \(lines.lowerBound) AND \(lines.upperBound)"
    }
}

extension CSVImportStaging {
    /// Removes the temporary table after the transaction, in a task of its
    /// own because a stopped import's is cancelled. Without an answer it goes
    /// with the connection.
    func remove(on session: Session, authorization: WriteAuthorization) async {
        let sql = dropping
        await Task {
            let events = QueryService.execute(
                sql, on: session, autoLimit: nil, recordHistory: false, authorization: authorization, isBackground: true
            )
            do { for try await _ in events {} } catch {}
        }.value
    }

    /// Moves the rows from the temporary table into the table. `lines` are the
    /// first and the last that a row was read from, and `count` how many rows
    /// there are. Throws a `Refusal` for what is wrong with a row.
    func apply(
        _ runner: TransactionScopeRunner, on session: Session, authorization: WriteAuthorization,
        lines: ClosedRange<Int>, count: Int
    ) async throws -> (added: Int?, changes: CSVImporter.Changes) {
        var staging = self
        if let collationsQuery {
            staging.collations = Self.indexCollations(over: key, from: try await runner.rows(of: collationsQuery))
        }
        return try await staging.move(runner, on: session, authorization: authorization, lines: lines, count: count)
    }

    private func move(
        _ runner: TransactionScopeRunner, on session: Session, authorization: WriteAuthorization,
        lines: ClosedRange<Int>, count: Int
    ) async throws -> (added: Int?, changes: CSVImporter.Changes) {
        if let twice = try await runner.rows(of: duplicatesQuery).first {
            guard case .int(let first)? = twice.first, case .int(let last)? = twice.last else {
                throw DriverError.queryFailed(message: "The server did not answer which lines have the same key.", code: nil)
            }
            throw CSVImporter.Refusal(failure: .init(line: Int(first), lastLine: Int(last), message: "", kind: .duplicateKey))
        }

        let step = Step(session: session, authorization: authorization, lines: lines)
        try await runner.run(marking)
        let known = try await runner.number(knownCountQuery)
        var changes = CSVImporter.Changes()
        var added: Int? = 0
        if known < count {
            added = try await step.run { insertion($0) }
            changes.leftOut += count - known - (added ?? count - known)
        }
        if !updates {
            changes.skipped = known
        } else if known == 0 {
            changes.updated = 0
        } else if let update {
            var changed = try await step.run(update)
            // A row that is gone since it was marked is neither updated nor
            // added. MySQL counts only the rows whose values are new
            // (https://dev.mysql.com/doc/refman/8.4/en/update.html).
            if changed != known {
                guard try await runner.number(goneCountQuery) == 0 else { throw CSVImporter.TableChangedDuringImport() }
                if driver == .mysql { changed = known }
            }
            changes.updated = changed
            changes.leftOut += known - (changed ?? known)
        } else {
            // Only key columns are mapped, and those are the same already.
            changes.updated = known
        }
        changes.isCounted = added != nil && (!updates || changes.updated != nil)
        if !outlivesRollback { try await runner.run(dropping) }
        return (added, changes)
    }

    /// One statement over all rows. When the server refuses it, the rows are
    /// halved until the one it refuses is left.
    private struct Step {
        let session: Session
        let authorization: WriteAuthorization
        let lines: ClosedRange<Int>

        func run(_ statement: @Sendable (ClosedRange<Int>?) -> String) async throws -> Int? {
            do {
                return try await session.runCountingApart(statement(nil), authorization: authorization)
            } catch let error as DriverError where error.refusesContent {
                // No row is on line 0. Refused without a row, as for a missing
                // privilege or a column that takes no value, the statement
                // has no line to blame.
                guard try await refusal(of: statement(0...0)) == nil else { throw error }
                var low = lines.lowerBound, high = lines.upperBound
                // The rows that go in stay, for a later one can depend on them.
                while low < high {
                    let middle = low + (high - low) / 2
                    if try await refusal(of: statement(low...middle)) == nil { low = middle + 1 } else { high = middle }
                }
                guard let refused = try await refusal(of: statement(low...low)) else { throw error }
                throw CSVImporter.Refusal(failure: .init(line: low, message: refused.localizedDescription))
            }
        }

        private func refusal(of sql: String) async throws -> DriverError? {
            do {
                _ = try await session.runCountingApart(sql, authorization: authorization)
                return nil
            } catch let error as DriverError where error.refusesContent {
                return error
            }
        }
    }
}

extension CSVImporter {
    /// The import failed for a reason that has its place in the file.
    struct Refusal: Error {
        let failure: Failure
    }
}

extension DriverError {
    /// The server read the statement and refused it for its content.
    fileprivate var refusesContent: Bool {
        if case .queryFailed = self { return !isStopByServer }
        return false
    }
}

extension Session {
    /// Runs `sql` behind a savepoint of the transaction that is open, so that
    /// the transaction can go on when the server refuses it. Returns how many
    /// rows it changed, nil when the server did not say.
    func runCountingApart(_ sql: String, authorization: WriteAuthorization) async throws -> Int? {
        var options = TransactionScope.Options(recordHistory: false, authorization: authorization, work: .csvImport)
        options.countsRows = true
        options.writes = true
        do {
            return try await TransactionScope.run(on: self, options: options) { runner -> (Int?, TransactionScope.End) in
                (try await runner.runCounting(sql).map(Int.init), .commit)
            }.value
        } catch let ended as OpenTransactionLost {
            // The transaction is the import's or the scope around it says so.
            throw TransactionEndedByServer(cause: ended.cause)
        }
    }
}

extension TransactionScopeRunner {
    func rows(of query: String) async throws -> [[BerryValue]] {
        let found = OSAllocatedUnfairLock<[[BerryValue]]>(initialState: [])
        try await run(query, line: nil) { event in
            if case .rows(let rows) = event { found.withLock { $0 += rows } }
        }
        return found.withLock { $0 }
    }

    func number(_ query: String) async throws -> Int {
        guard case .int(let number)? = try await rows(of: query).first?.first else {
            throw DriverError.queryFailed(message: "The server did not answer how many rows there are.", code: nil)
        }
        return Int(number)
    }
}
