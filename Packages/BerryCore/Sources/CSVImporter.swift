import BerryDriverKit
import Foundation

/// CSV → table import. Maps source columns
/// to table columns, generates batched multi-row INSERTs through the single
/// SQL path, and runs the whole import in one `TransactionScope`: any error
/// rolls everything back and is reported against the offending source line.
///
/// The happy path is batched for speed; on a batch error the importer replays
/// that batch in halves, in a transaction it always rolls back, to pinpoint
/// the exact failing line before returning. An engine without transactions
/// keeps the batches that succeeded, and would keep the replayed rows too, so
/// there the failure names the lines of the whole batch instead. On MySQL and
/// MariaDB the table's engine decides that, not the connection.
///
/// One approval covers every statement of an import, the replay included,
/// and none of them reaches the query history: they hold the file's rows, and
/// the assistant can read the history.
///
/// The rows are taken from their source as they are sent, so that a file of
/// any size takes the memory of one batch.
public enum CSVImporter {
    public struct ColumnMapping: Sendable, Equatable {
        public let csvIndex: Int
        public let tableColumn: String
        /// The type the catalog names for the column, by which `ColumnText`
        /// reads a field; with nil every field is sent as text.
        public let catalogType: String?
        public let emptyFields: EmptyFieldValue
        /// The column holds true or false, and the file has the words. Not
        /// every server reads those.
        public let isTruthValue: Bool
        public init(
            csvIndex: Int, tableColumn: String, catalogType: String? = nil, emptyFields: EmptyFieldValue = .null,
            isTruthValue: Bool = false
        ) {
            self.csvIndex = csvIndex
            self.tableColumn = tableColumn
            self.catalogType = catalogType
            self.emptyFields = emptyFields
            self.isTruthValue = isTruthValue
        }

        /// The text of the field that goes into the column, nil for NULL. A
        /// record that ends before the field has an empty one.
        public func text(in record: CSVParser.Record, nullMarker: String?) -> String? {
            let field = csvIndex < record.fields.count ? record.fields[csvIndex] : ""
            guard field.isEmpty else { return field == nullMarker ? nil : field }
            return switch emptyFields {
            case .null: nil
            case .text: field
            case .asWritten: record.isQuotedEmpty(csvIndex) ? field : nil
            }
        }
    }

    /// What an empty field of a column is stored as.
    public enum EmptyFieldValue: Sendable, CaseIterable {
        case null
        case text
        /// `""` as an empty text and nothing as NULL. An export of this app
        /// writes them so, and PostgreSQL's `COPY` reads them so
        /// (https://www.postgresql.org/docs/current/sql-copy.html).
        case asWritten

        /// The one that fits `column` when the file has `fields` there. A
        /// column that takes an empty text and no NULL takes nothing else.
        public static func fitting(_ column: ColumnInfo, for fields: CSVFile.EmptyFields) -> EmptyFieldValue {
            guard ColumnText.takesEmptyText(column.declaredType) else { return .null }
            if !column.isNullable || fields == .quoted { return .text }
            return fields.contains(.quoted) ? .asWritten : .null
        }
    }

    /// A field for a binary column that holds only part of a binary value.
    /// Sent as text, its characters would be stored in place of the bytes.
    public struct IncompleteBinaryValue: LocalizedError, Equatable {
        /// The line its row starts on.
        public let line: Int
        public let column: String

        public var errorDescription: String? {
            "Line \(line): the value for the binary column \"\(column)\" is not complete hexadecimal text."
        }
    }

    /// The file the rows were read from, as the confirmation names it.
    public struct SourceFile: Sendable, Equatable {
        public let name: String
        public let byteCount: Int64?

        public init(name: String, byteCount: Int64? = nil) {
            self.name = name
            self.byteCount = byteCount
        }

        public init(url: URL) {
            let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            self.init(name: url.lastPathComponent, byteCount: size.map(Int64.init))
        }
    }

    public struct Failure: Sendable, Equatable {
        /// The line the failed row starts on, or the first line of the batch
        /// that failed when the row is not known. Nil when no row had been
        /// sent that is not accounted for.
        public let line: Int?
        /// The line the last row of that batch starts on; equal to `line`
        /// when the row is known.
        public let lastLine: Int?
        /// What the server or the driver said, or, for what did not come from
        /// them, a text that is to be translated by its `kind`.
        public let message: String
        public let cause: Cause
        public let kind: Kind

        public enum Kind: Sendable, Equatable {
            case reported
            /// The file changed while it was read.
            case fileChanged
            /// The error ended the transaction that was open before the
            /// import too.
            case endedOpenTransaction
            /// The rows on both lines have the same key.
            case duplicateKey
        }

        public enum Cause: Sendable, Equatable {
            /// The rows between the lines are not in the table.
            case failed
            /// The server refused one of the rows between the lines, and the
            /// table's engine keeps the rows that its statement had stored by
            /// then, which are at most `maximum`.
            case failedPartway(maximum: Int)
            /// The import was stopped on an engine without transactions. The
            /// server did not confirm the rows between the lines.
            case stopped
            /// No answer came, as after a lost connection, so the rows
            /// between the lines can be in the table. Without lines it was
            /// the answer to the COMMIT. Also used when nothing says whether
            /// the table's engine undid the rows.
            case unanswered
        }

        public init(line: Int?, lastLine: Int? = nil, message: String, cause: Cause = .failed, kind: Kind = .reported) {
            self.line = line
            self.lastLine = lastLine ?? line
            self.message = message
            self.cause = cause
            self.kind = kind
        }
    }

    public struct Result: Sendable, Equatable {
        /// The rows known to be in the table. With a `failure` it is more
        /// than 0 only on an engine without transactions, which kept the
        /// batches before the failed one.
        public let insertedRows: Int
        public let failure: Failure?
        /// A ROLLBACK of the transaction that the import ran in may leave the
        /// rows, because of the table's engine.
        public var mayOutliveRollback = false
        /// Nil when the rows were only added.
        public var changes: Changes?
        /// The import failed, and the table that it made is still there.
        public var leavesTable = false
    }

    /// The bytes of text one `INSERT` takes from the file, the bound of a SQL
    /// export (`SQLInsertRowEncoder.batchByteLimit`). A server refuses a
    /// statement above its own limit, and then no line of the file is to
    /// blame.
    public static let batchByteLimit = 4 * 1024 * 1024

    /// Takes the rows of an import from their source, a batch at a time.
    private struct Batches {
        let next: () throws -> CSVParser.Record?
        let size: Int
        let byteLimit: Int
        let mapping: [ColumnMapping]
        /// Read already, and too long for the batch before it.
        private var held: CSVParser.Record?

        init(_ rows: some CSVRowSource, size: Int, byteLimit: Int, mapping: [ColumnMapping]) throws {
            next = try rows.makeReader()
            self.size = size
            self.byteLimit = byteLimit
            self.mapping = mapping
        }

        /// The records that go into one `INSERT`: at most `size`, and no more
        /// text than `byteLimit`, except for a single longer record. Empty
        /// once there are none left.
        mutating func batch() throws -> [CSVParser.Record] {
            var batch: [CSVParser.Record] = []
            var bytes = 0
            while batch.count < size, let record = try held ?? next() {
                held = nil
                for column in mapping where column.csvIndex < record.fields.count {
                    bytes += record.fields[column.csvIndex].utf8.count
                }
                if bytes > byteLimit, !batch.isEmpty {
                    held = record
                    break
                }
                batch.append(record)
            }
            return batch
        }
    }

    /// The most rows one `INSERT` brings unless the person chooses otherwise.
    /// DynamoDB takes one item per statement
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.insert.html).
    /// libSQL gets more in one: each statement is an HTTP request, and the
    /// server ends a transaction after 5 seconds when another connection
    /// waits to write.
    public static func batchSize(on driver: DriverID?) -> Int {
        switch driver {
        case .dynamodb: 1
        case .libsql: 1_000
        default: 100
        }
    }

    /// One multi-row `INSERT` for `batch`, every field written by
    /// the dialect, so it takes the dialect's escaping. `isStaged` is for the
    /// table of `CSVImportStaging`, which also holds each row's line.
    static func insertSQL(
        _ batch: some Collection<CSVParser.Record>,
        into table: TableRef,
        mapping: [ColumnMapping],
        nullMarker: String? = nil,
        isStaged: Bool = false,
        dialect: any SQLDialect
    ) -> String {
        let own = isStaged ? CSVImportStaging.ownColumns : []
        let columns = (own + mapping.map(\.tableColumn)).map(dialect.quoteIdentifier).joined(separator: ", ")
        let types = mapping.map { ColumnText(catalogType: $0.catalogType) }
        let literals = mapping.map { dialect.literalWriter(to: $0.catalogType) }
        let tuples = batch.map { record in
            let values = mapping.indices.map { index in
                guard let value = mapping[index].text(in: record, nullMarker: nullMarker) else { return literals[index](.null) }
                if mapping[index].isTruthValue, let truth = CSVValueKind.truth(of: value) { return dialect.boolLiteral(truth) }
                // `import` refused the file if this is nil for any field.
                return literals[index](types[index].imported(value) ?? .text(value))
            }
            return "(" + (isStaged ? "\(record.line), 0, " : "") + values.joined(separator: ", ") + ")"
        }
        return "INSERT INTO \(dialect.qualifiedName(of: table)) (\(columns)) VALUES\n  "
            + tuples.joined(separator: ",\n  ")
    }

    /// Imports data rows (without a header). Rows the server refuses are in
    /// the result. An error that no line caused, such as a refused COMMIT, is
    /// thrown, and so is a cancelled import that left nothing behind.
    ///
    /// Asks through `presenter` once, before anything is written, when the
    /// session's policy asks for it, and throws `DriverError.cancelled` when
    /// refused, or `DriverError.notSent` when the connection was lost while it
    /// asked. `file` is what that question names; without one it names the
    /// table. Throws `IncompleteBinaryValue` before it asks. A batch ends at
    /// `batchSize` rows or `batchByteLimit`, whichever comes first, and
    /// `onProgress` gets the rows sent so far after each one. A field that is
    /// `nullMarker` is NULL.
    ///
    /// A `mode` other than `add` changes the table as a whole or not at all,
    /// so it throws `ModeNeedsTransactions` where that cannot be had. One that
    /// compares keys throws `MissingKeyValue` before it asks.
    public static func `import`(
        records: some CSVRowSource,
        into table: TableRef,
        mapping: [ColumnMapping],
        mode: Mode = .add,
        nullMarker: String? = nil,
        batchSize: Int? = nil,
        batchByteLimit: Int = CSVImporter.batchByteLimit,
        from file: SourceFile? = nil,
        on session: Session,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        onProgress: @Sendable (Int) -> Void = { _ in }
    ) async throws -> Result {
        guard records.count > 0, !mapping.isEmpty else {
            return Result(insertedRows: 0, failure: nil)
        }
        let binaryColumns = mapping.filter { BinaryText.isBinary($0.catalogType) }
        let keyColumns = mapping.filter { mode.key?.contains($0.tableColumn) == true }
        guard mode == .add || session.supportsTransactions, keyColumns.count == mode.key?.count ?? 0 else {
            throw ModeNeedsTransactions()
        }
        if !binaryColumns.isEmpty || !keyColumns.isEmpty {
            let next = try records.makeReader()
            while let record = try next() {
                try Task.checkCancellation()
                for column in keyColumns where column.text(in: record, nullMarker: nullMarker) == nil {
                    throw MissingKeyValue(line: record.line, column: column.tableColumn)
                }
                for column in binaryColumns {
                    guard let text = column.text(in: record, nullMarker: nullMarker), BinaryText.read(text) == .incomplete else { continue }
                    throw IncompleteBinaryValue(line: record.line, column: column.tableColumn)
                }
            }
        }
        // A temporary table can hide the one with the same name, and is gone
        // with its connection.
        let connection = session.tieRun()
        defer { connection.end() }
        guard let authorization = try await QueryService.authorizeRowImport(
            from: file, rowCount: records.count, into: table, mode: mode, on: session, presenter: presenter
        ) else { throw DriverError.cancelled }
        do {
            try connection.requirePresent()
        } catch {
            authorization.finish()
            throw error
        }
        return try await importRows(
            records, into: table, mapping: mapping, mode: mode, nullMarker: nullMarker,
            batchSize: batchSize ?? Self.batchSize(on: session.config.driver),
            batchByteLimit: batchByteLimit, on: session, authorization: authorization, onProgress: onProgress
        )
    }

    /// Imports `records` under `authorization`, which ends with the import.
    static func importRows(
        _ records: some CSVRowSource,
        into table: TableRef,
        mapping: [ColumnMapping],
        mode requested: Mode = .add,
        nullMarker: String? = nil,
        batchSize: Int,
        batchByteLimit: Int = CSVImporter.batchByteLimit,
        on session: Session,
        authorization: WriteAuthorization,
        onProgress: @Sendable (Int) -> Void = { _ in }
    ) async throws -> Result {
        defer { authorization.finish() }
        let session = session.requiring(database: table.catalog)
        let staging = CSVImportStaging(table: table, mapping: mapping, mode: requested, session: session)
        var mode = requested
        if case .create(let design) = mode, session.dialect.transactions.ddl == .implicitCommit {
            // No transaction can hold the table and its rows here.
            do {
                _ = try await TransactionScope.run(
                    design.statements(driver: session.config.driver, dialect: session.dialect), on: session,
                    changesSchema: true, authorization: authorization
                )
            } catch where session.mayHaveApplied(error) {
                switch await isNewTableThere(table, on: session) {
                case true?: throw CreatedTableStays(cause: error)
                case false?: throw error
                case nil: throw CreatedTableStays(cause: error, isCertain: false)
                }
            }
            mode = .add
        }
        let isTableSaved = mode != requested
        let result: Swift.Result<Result, any Error>
        do {
            result = .success(try await load(
                records, into: table, mapping: mapping, mode: mode, staging: staging, nullMarker: nullMarker,
                batchSize: batchSize, batchByteLimit: batchByteLimit, on: session, authorization: authorization,
                onProgress: onProgress
            ))
        } catch {
            result = .failure(error)
        }
        if let staging, staging.outlivesRollback { await staging.remove(on: session, authorization: authorization) }
        guard isTableSaved else { return try result.get() }
        do {
            var loaded = try result.get()
            loaded.leavesTable = loaded.failure != nil
            return loaded
        } catch {
            throw CreatedTableStays(cause: error)
        }
    }

    /// Whether the table is there that a CREATE TABLE was to make which ended
    /// without an answer. Nil when the server does not say. The new table has
    /// no rows, so one that has some was made by somebody else.
    private static func isNewTableThere(_ table: TableRef, on session: Session) async -> Bool? {
        // The task of a stopped import is cancelled, and would send nothing.
        await Task { () -> Bool? in
            do {
                return try await QueryService.holdsRows(table, on: session).map { !$0 }
            } catch DriverError.queryFailed(_, code: 1146?, _) {
                // The table does not exist
                // (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html#error_er_no_such_table).
                return false
            } catch {
                return nil
            }
        }.value
    }

    private static func load(
        _ records: some CSVRowSource,
        into table: TableRef,
        mapping: [ColumnMapping],
        mode: Mode,
        staging: CSVImportStaging?,
        nullMarker: String?,
        batchSize: Int,
        batchByteLimit: Int,
        on session: Session,
        authorization: WriteAuthorization,
        onProgress: @Sendable (Int) -> Void
    ) async throws -> Result {
        // What runs before the rows, also when a batch is replayed. A TRUNCATE
        // would commit on MySQL, and fail on a table that a key refers to.
        var creation: [String] = []
        if case .create(let design) = mode {
            creation = try design.statements(driver: session.config.driver, dialect: session.dialect)
        }
        let emptying = mode == .replace ? "DELETE FROM \(session.dialect.qualifiedName(of: table))" : nil
        let preparation = staging?.preparation ?? emptying.map { [$0] } ?? creation

        @Sendable func insertSQL(_ batch: [CSVParser.Record]) -> String {
            Self.insertSQL(
                batch, into: staging?.staged ?? table, mapping: mapping, nullMarker: nullMarker,
                isStaged: staging != nil, dialect: session.dialect
            )
        }

        var options = TransactionScope.Options(recordHistory: false, authorization: authorization, work: .csvImport)
        options.writes = true
        // Nil when the server did not say.
        var undoesRows: Bool? = session.supportsTransactions
        var inserted = 0
        var changes: Changes?
        // Of the rows sent, where some may only change others.
        var added: Int?
        // Sent, and not known to be in the table.
        var sent: [CSVParser.Record] = []
        // Of all rows sent.
        var firstLine: Int?, lastLine: Int?
        var isReadyToCommit = false
        // Whether the rows go into a transaction that the user opened. Until
        // the scope has asked the server, the statements sent so far tell.
        let tracker = SessionStateTracker.shared
        var isJoined = tracker.openTransactionOrigin(for: session.id) != nil
        // Nothing says how many of the rows stayed.
        func unconfirmed(_ error: any Error) -> Result {
            let failure = Failure(FailedBatch(records: sent, error: error), on: session, undoesRows: true, isJoined: isJoined)
            return Result(insertedRows: 0, failure: Failure(
                line: firstLine, lastLine: lastLine, message: failure.message,
                cause: error.isCancellation ? .stopped : .unanswered, kind: failure.kind
            ))
        }
        let outcome: TransactionScope.Outcome<FailedBatch?>
        do {
            outcome = try await TransactionScope.run(on: session, options: options) { runner -> (FailedBatch?, TransactionScope.End) in
                do {
                    isJoined = tracker.isTransactionJoined(for: session.id)
                    // In here, where it waits for its turn as the rows do.
                    if undoesRows == true { undoesRows = try await Self.undoesRows(of: table, on: session) }
                    guard mode == .add || undoesRows == true else { throw ModeNeedsTransactions() }
                    if let emptying {
                        let removed = try await session.runCountingApart(emptying, authorization: authorization)
                        changes = Changes(removed: removed, isCounted: removed != nil)
                    } else {
                        for sql in preparation { try await runner.run(sql) }
                    }
                    let mayRepeat = try await hoursMayRepeat(in: mapping, on: session, authorization: authorization)
                    var batches = try Batches(records, size: max(1, batchSize), byteLimit: batchByteLimit, mapping: mapping)
                    while true {
                        try Task.checkCancellation()
                        let batch = try batches.batch()
                        if batch.isEmpty { break }
                        sent = batch
                        firstLine = firstLine ?? batch.first?.line
                        lastLine = batch.last?.line
                        if mayRepeat {
                            try await requireSingleMoments(
                                in: batch, mapping: mapping, nullMarker: nullMarker, on: session, authorization: authorization
                            )
                        }
                        try await runner.run(insertSQL(batch))
                        sent = []
                        inserted += batch.count
                        onProgress(inserted)
                    }
                    // The file was cut off or grew while it was read.
                    guard inserted == records.count else { throw CSVFile.Changed() }
                    if let staging, let firstLine, let lastLine {
                        let applied = try await staging.apply(
                            runner, on: session, authorization: authorization, lines: firstLine...lastLine, count: inserted
                        )
                        changes = applied.changes
                        added = applied.added
                    }
                    isReadyToCommit = true
                    return (nil, .commit)
                } catch let ended as TransactionEndedByServer {
                    // The scope has nothing left to roll back.
                    throw ended
                } catch {
                    return (FailedBatch(records: sent, error: error), .rollback)
                }
            }
        } catch where undoesRows == nil && firstLine != nil {
            return unconfirmed(error)
        } catch where undoesRows == false && firstLine != nil {
            // What ended the transaction left the rows where they are.
            let isComplete = inserted == records.count && (error.isCancellation || Failure.isUnanswered(error, on: session))
            let batch = FailedBatch(records: sent, error: error)
            return Result(
                insertedRows: inserted,
                failure: isComplete ? nil : Failure(batch, on: session, undoesRows: false, isJoined: isJoined)
            )
        } catch where !error.isCancellation && Failure.isUnanswered(error, on: session) {
            // The server undoes a transaction whose connection is gone, so
            // only a COMMIT without an answer can have saved the rows. None
            // was sent for a transaction of the user's.
            return Result(insertedRows: 0, failure: Failure(
                line: nil, message: error.localizedDescription, cause: isReadyToCommit && !isJoined ? .unanswered : .failed,
                kind: isJoined && error.isLostConnection ? .endedOpenTransaction : .reported
            ))
        }
        guard let failed = outcome.value else {
            let mayOutlive = session.supportsTransactions && undoesRows != true
            return Result(
                insertedRows: staging == nil ? inserted : added ?? 0, failure: nil, mayOutliveRollback: mayOutlive,
                changes: changes
            )
        }
        if let refusal = failed.error as? Refusal { return Result(insertedRows: 0, failure: refusal.failure) }
        if failed.error is ModeNeedsTransactions { throw failed.error }
        if undoesRows == nil, firstLine != nil { return unconfirmed(failed.error) }
        let failure = Failure(failed, on: session, undoesRows: undoesRows != false, isJoined: isJoined)
        guard outcome.isAtomic, undoesRows != false else { return Result(insertedRows: inserted, failure: failure) }
        if let repeated = failed.error as? RepeatedHourError { throw repeated }
        // A replay finds the line the server refuses; no line caused these.
        // A lost connection has undone the transaction.
        if failure.cause == .unanswered {
            return Result(insertedRows: 0, failure: Failure(
                line: failure.line, lastLine: failure.lastLine, message: failure.message, kind: failure.kind
            ))
        }
        if failed.records.isEmpty || failed.error.isCancellation { throw failed.error }
        if case .databaseChanged? = failed.error as? DriverError { throw failed.error }
        // Nor is a line to blame for a limit of the server, which a replay
        // would wait for once more.
        if (failed.error as? DriverError)?.isStopByServer == true { return Result(insertedRows: 0, failure: failure) }
        // Not sent, since the connection went between two batches.
        if failed.error.endsWithConnection { return Result(insertedRows: 0, failure: failure) }
        let line = try await pinpoint(failed, after: preparation, insertSQL: insertSQL, on: session, options: options)
        // No single row fails when only the batch trips a constraint; the
        // batch's own error and lines then say what is known.
        return Result(insertedRows: 0, failure: line ?? failure)
    }

    /// Whether a column stores moments and the clock of the session shows some
    /// times twice. Asked once, since the import has the session to itself.
    private static func hoursMayRepeat(
        in mapping: [ColumnMapping], on session: Session, authorization: WriteAuthorization
    ) async throws -> Bool {
        guard let dialect = session.dialect as? any MomentLiteralWriting,
              mapping.contains(where: { column in column.catalogType.map { dialect.isMomentType($0) } == true })
        else { return false }
        let zone = try await RepeatedHours.zone(of: session, dialect: dialect, authorization: authorization)
        return zone?.repeatsHours == true
    }

    /// Throws `RepeatedHourError` for a moment that the server would store as
    /// another one. A time without a zone in the file names none.
    private static func requireSingleMoments(
        in batch: [CSVParser.Record], mapping: [ColumnMapping], nullMarker: String?, on session: Session,
        authorization: WriteAuthorization
    ) async throws {
        guard let dialect = session.dialect as? any MomentLiteralWriting else { return }
        let columns = mapping.filter { column in column.catalogType.map { dialect.isMomentType($0) } == true }
        var places: [RepeatedHours.Place] = []
        for record in batch {
            for column in columns {
                guard let text = column.text(in: record, nullMarker: nullMarker),
                      let literal = dialect.momentLiteral(text)
                else { continue }
                let error = RepeatedHourError(column: column.tableColumn, value: text, line: record.line)
                places.append(.init(literal: literal, error: error, isMoment: true))
            }
        }
        guard !places.isEmpty else { return }
        try await RepeatedHours.requireNone(in: places, dialect: dialect, on: session, authorization: authorization)
    }

    /// Whether a rollback takes rows out of `table` again. MySQL and MariaDB
    /// run a transaction over a table of any engine, and one without support
    /// for it, such as MyISAM, keeps its rows
    /// (https://dev.mysql.com/doc/refman/8.4/en/nontransactional-tables.html).
    /// Nil when that cannot be read. A view has no engine and counts as one
    /// that undoes them.
    public static func undoesRows(of table: TableRef, on session: Session) async throws -> Bool? {
        guard session.supportsTransactions else { return false }
        guard session.config.driver == .mysql else { return true }
        do {
            return try await session.introspector.tableStats(table).engineSupportsTransactions ?? true
        } catch where !error.isCancellation && !error.isLostConnection {
            return nil
        }
    }

    /// The batch an import stopped at, and why.
    fileprivate struct FailedBatch: Sendable {
        let records: [CSVParser.Record]
        let error: any Error
    }

    /// Replays a failed batch to find the exact source line that errors; the
    /// transaction it runs in is always rolled back. Throws only
    /// `OpenTransactionLost`, since the replay can then have cost the user
    /// more than the import.
    ///
    /// Each half that is refused is undone behind a savepoint, so a batch of
    /// 1000 rows takes 10 tries and one for the line itself. Some errors take
    /// the savepoint with them, such as a failed conversion on SQL Server or
    /// ON CONFLICT ROLLBACK on SQLite. What is left is then sent row by row in
    /// a second transaction, which ends with the first refusal anyway.
    private static func pinpoint(
        _ batch: FailedBatch, after preparation: [String], insertSQL: @Sendable ([CSVParser.Record]) -> String,
        on session: Session, options: TransactionScope.Options
    ) async throws -> Failure? {
        var options = options
        options.continueOnError = true
        let search = RefusedRow(among: batch.records)
        do {
            for inHalves in [true, false] {
                let found = try await TransactionScope.run(on: session, options: options) { runner -> (Failure?, TransactionScope.End) in
                    for sql in preparation {
                        if let failed = try await runner.run(sql) { throw failed.error }
                    }
                    if !search.accepted.isEmpty, let failed = try await runner.run(insertSQL(search.accepted)) { throw failed.error }
                    while let rows = search.next(inHalves: inHalves) {
                        let error: any Error
                        do {
                            guard let refusal = try await runner.run(insertSQL(rows)) else {
                                search.accept(rows.count)
                                continue
                            }
                            error = refusal.error
                        } catch let ended as TransactionEndedByServer where !ended.cause.endsWithConnection {
                            error = ended.cause
                            search.lostTransaction = true
                        }
                        // The limit was reached before the line was found.
                        if (error as? DriverError)?.isStopByServer == true { throw error }
                        if rows.count == 1 {
                            return (Failure(line: rows[0].line, message: error.localizedDescription), .rollback)
                        }
                        search.refuse(rows.count)
                        if search.lostTransaction { break }
                    }
                    return (nil, .rollback)
                }.value
                if let found { return found }
                guard search.lostTransaction else { return nil }
                search.lostTransaction = false
            }
            return nil
        } catch let lost as OpenTransactionLost {
            throw lost
        } catch {
            return nil
        }
    }

    /// The part of a refused batch that holds the first refused row.
    private final class RefusedRow {
        private let records: [CSVParser.Record]
        private var start = 0
        private var end: Int
        /// An error ended the transaction, and the accepted rows with it.
        var lostTransaction = false

        init(among records: [CSVParser.Record]) {
            self.records = records
            end = records.count
        }

        var accepted: [CSVParser.Record] { Array(records[..<start]) }

        /// What to send next, nil when every row was accepted.
        func next(inHalves: Bool) -> [CSVParser.Record]? {
            guard start < end else { return nil }
            return Array(records[start..<(inHalves ? start + (end - start + 1) / 2 : start + 1)])
        }

        func accept(_ count: Int) { start += count }
        func refuse(_ count: Int) { end = start + count }
    }
}

extension CSVImporter.Failure {
    /// Whether rows can be in the table that `Result.insertedRows` leaves out.
    public var mayHaveLeftRows: Bool {
        switch cause {
        case .failed: false
        case .failedPartway, .unanswered: true
        case .stopped: line != nil
        }
    }

    /// The failure of `batch` as a whole. In a table whose rows it cannot
    /// undo, MySQL keeps those that an `INSERT` stored before the refused one
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sql-mode-strict).
    /// `isJoined` when the user had a transaction open, which ends with the
    /// connection too.
    fileprivate init(_ batch: CSVImporter.FailedBatch, on session: Session, undoesRows: Bool, isJoined: Bool) {
        let lost = batch.error as? OpenTransactionLost
        let endsTransaction = lost != nil || (isJoined && batch.error.isLostConnection)
        let isPartway = !undoesRows && session.config.driver == .mysql && batch.records.count > 1
        self.init(
            line: batch.records.first?.line, lastLine: batch.records.last?.line,
            message: (lost?.cause ?? batch.error).localizedDescription,
            cause: batch.error.isCancellation ? .stopped
                : Self.isUnanswered(batch.error, on: session) ? .unanswered
                : isPartway ? .failedPartway(maximum: batch.records.count - 1) : .failed,
            kind: endsTransaction ? .endedOpenTransaction : batch.error is CSVFile.Changed ? .fileChanged : .reported
        )
    }

    fileprivate static func isUnanswered(_ error: any Error, on session: Session) -> Bool {
        session.mayHaveApplied(error) || error.isLostConnection
    }
}

/// The rows of an import, taken one after another.
public protocol CSVRowSource: Sendable {
    var count: Int { get }
    /// Reads from the first row on. The function returns nil behind the last.
    func makeReader() throws -> () throws -> CSVParser.Record?
}

extension Array: CSVRowSource where Element == CSVParser.Record {
    public func makeReader() -> () throws -> CSVParser.Record? {
        var rows = makeIterator()
        return { rows.next() }
    }
}
