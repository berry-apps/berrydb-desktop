import BerryDriverKit
import Foundation

/// CSV → table import. Maps source columns
/// to table columns, generates batched multi-row INSERTs through the single
/// SQL path, and runs the whole import in one `TransactionScope`: any error
/// rolls everything back and is reported against the offending source line.
///
/// The happy path is batched for speed; on a batch error the importer replays
/// that batch row-by-row in a transaction it always rolls back, to pinpoint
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
        public init(
            csvIndex: Int, tableColumn: String, catalogType: String? = nil, emptyFields: EmptyFieldValue = .null
        ) {
            self.csvIndex = csvIndex
            self.tableColumn = tableColumn
            self.catalogType = catalogType
            self.emptyFields = emptyFields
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
        public let message: String
        public let cause: Cause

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
            /// the answer to the COMMIT.
            case unanswered
        }

        public init(line: Int?, lastLine: Int? = nil, message: String, cause: Cause = .failed) {
            self.line = line
            self.lastLine = lastLine ?? line
            self.message = message
            self.cause = cause
        }
    }

    public struct Result: Sendable, Equatable {
        /// The rows known to be in the table. With a `failure` it is more
        /// than 0 only on an engine without transactions, which kept the
        /// batches before the failed one.
        public let insertedRows: Int
        public let failure: Failure?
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
    public static func batchSize(on driver: DriverID?) -> Int { driver == .dynamodb ? 1 : 100 }

    /// One multi-row `INSERT` for `batch`, every field written by
    /// the dialect, so it takes the dialect's escaping.
    static func insertSQL(
        _ batch: some Collection<CSVParser.Record>,
        into table: TableRef,
        mapping: [ColumnMapping],
        nullMarker: String? = nil,
        dialect: any SQLDialect
    ) -> String {
        let columns = mapping.map { dialect.quoteIdentifier($0.tableColumn) }.joined(separator: ", ")
        let types = mapping.map { ColumnText(catalogType: $0.catalogType) }
        let literals = mapping.map { dialect.literalWriter(to: $0.catalogType) }
        let tuples = batch.map { record in
            let values = mapping.indices.map { index in
                guard let value = mapping[index].text(in: record, nullMarker: nullMarker) else { return literals[index](.null) }
                // `import` refused the file if this is nil for any field.
                return literals[index](types[index].imported(value) ?? .text(value))
            }
            return "(" + values.joined(separator: ", ") + ")"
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
    /// refused. `file` is what that question names; without one it names the
    /// table. Throws `IncompleteBinaryValue` before it asks. A batch ends at
    /// `batchSize` rows or `batchByteLimit`, whichever comes first, and
    /// `onProgress` gets the rows sent so far after each one. A field that is
    /// `nullMarker` is NULL.
    public static func `import`(
        records: some CSVRowSource,
        into table: TableRef,
        mapping: [ColumnMapping],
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
        if !binaryColumns.isEmpty {
            let next = try records.makeReader()
            while let record = try next() {
                try Task.checkCancellation()
                for column in binaryColumns {
                    guard let text = column.text(in: record, nullMarker: nullMarker), BinaryText.read(text) == .incomplete else { continue }
                    throw IncompleteBinaryValue(line: record.line, column: column.tableColumn)
                }
            }
        }
        guard let authorization = try await QueryService.authorizeRowImport(
            from: file, rowCount: records.count, into: table, on: session, presenter: presenter
        ) else { throw DriverError.cancelled }
        return try await importRows(
            records, into: table, mapping: mapping, nullMarker: nullMarker,
            batchSize: batchSize ?? Self.batchSize(on: session.config.driver),
            batchByteLimit: batchByteLimit, on: session, authorization: authorization, onProgress: onProgress
        )
    }

    /// Imports `records` under `authorization`, which ends with the import.
    static func importRows(
        _ records: some CSVRowSource,
        into table: TableRef,
        mapping: [ColumnMapping],
        nullMarker: String? = nil,
        batchSize: Int,
        batchByteLimit: Int = CSVImporter.batchByteLimit,
        on session: Session,
        authorization: WriteAuthorization,
        onProgress: @Sendable (Int) -> Void = { _ in }
    ) async throws -> Result {
        defer { authorization.finish() }
        let session = session.requiring(database: table.catalog)

        @Sendable func insertSQL(_ batch: [CSVParser.Record]) -> String {
            Self.insertSQL(batch, into: table, mapping: mapping, nullMarker: nullMarker, dialect: session.dialect)
        }

        let options = TransactionScope.Options(recordHistory: false, authorization: authorization, work: .csvImport)
        let undoesRows = try await Self.undoesRows(of: table, on: session)
        var inserted = 0
        // Sent, and not known to be in the table.
        var sent: [CSVParser.Record] = []
        let outcome: TransactionScope.Outcome<FailedBatch?>
        do {
            outcome = try await TransactionScope.run(on: session, options: options) { runner -> (FailedBatch?, TransactionScope.End) in
                do {
                    var batches = try Batches(records, size: max(1, batchSize), byteLimit: batchByteLimit, mapping: mapping)
                    while true {
                        try Task.checkCancellation()
                        let batch = try batches.batch()
                        if batch.isEmpty { break }
                        sent = batch
                        try await runner.run(insertSQL(batch))
                        sent = []
                        inserted += batch.count
                        onProgress(inserted)
                    }
                    // The file was cut off or grew while it was read.
                    guard inserted == records.count else { throw CSVFile.Changed() }
                    return (nil, .commit)
                } catch {
                    return (FailedBatch(records: sent, error: error), .rollback)
                }
            }
        } catch where !undoesRows && (inserted > 0 || !sent.isEmpty) {
            // What ended the transaction left the rows where they are.
            let isComplete = inserted == records.count && (error.isCancellation || Failure.isUnanswered(error, on: session))
            return Result(
                insertedRows: inserted,
                failure: isComplete ? nil : Failure(FailedBatch(records: sent, error: error), on: session, undoesRows: false)
            )
        } catch where !error.isCancellation && Failure.isUnanswered(error, on: session) && inserted == records.count {
            return Result(
                insertedRows: 0, failure: Failure(line: nil, message: error.localizedDescription, cause: .unanswered)
            )
        }
        guard let failed = outcome.value else { return Result(insertedRows: inserted, failure: nil) }
        let failure = Failure(failed, on: session, undoesRows: undoesRows)
        guard outcome.isAtomic, undoesRows else { return Result(insertedRows: inserted, failure: failure) }
        // A replay finds the line the server refuses; no line caused these.
        // A lost connection has undone the transaction.
        if failure.cause == .unanswered {
            return Result(insertedRows: 0, failure: Failure(line: failure.line, lastLine: failure.lastLine, message: failure.message))
        }
        if failed.records.isEmpty || failed.error.isCancellation { throw failed.error }
        if case .databaseChanged? = failed.error as? DriverError { throw failed.error }
        let line = try await pinpoint(failed, insertSQL: insertSQL, on: session, options: options)
        // No single row fails when only the batch trips a constraint; the
        // batch's own error and lines then say what is known.
        return Result(insertedRows: 0, failure: line ?? failure)
    }

    /// Whether a rollback takes rows out of `table` again. MySQL and MariaDB
    /// run a transaction over a table of any engine, and one without support
    /// for it, such as MyISAM, keeps its rows
    /// (https://dev.mysql.com/doc/refman/8.4/en/nontransactional-tables.html).
    private static func undoesRows(of table: TableRef, on session: Session) async throws -> Bool {
        guard session.supportsTransactions else { return false }
        guard session.config.driver == .mysql else { return true }
        let stats = try? await session.introspector.tableStats(table)
        try Task.checkCancellation()
        return stats?.engineSupportsTransactions ?? true
    }

    /// The batch an import stopped at, and why.
    fileprivate struct FailedBatch: Sendable {
        let records: [CSVParser.Record]
        let error: any Error
    }

    /// Replays a failed batch one record at a time to find the exact source
    /// line that errors; the transaction it runs in is always rolled back.
    /// Throws only `OpenTransactionLost`, since the replay can then have cost
    /// the user more than the import.
    private static func pinpoint(
        _ batch: FailedBatch, insertSQL: @Sendable ([CSVParser.Record]) -> String, on session: Session,
        options: TransactionScope.Options
    ) async throws -> Failure? {
        do {
            return try await TransactionScope.run(on: session, options: options) { runner -> (Failure?, TransactionScope.End) in
                for record in batch.records {
                    do {
                        try await runner.run(insertSQL([record]))
                    } catch {
                        return (Failure(line: record.line, message: error.localizedDescription), .rollback)
                    }
                }
                return (nil, .rollback)
            }.value
        } catch let lost as OpenTransactionLost {
            throw lost
        } catch {
            return nil
        }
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
    fileprivate init(_ batch: CSVImporter.FailedBatch, on session: Session, undoesRows: Bool) {
        let isPartway = !undoesRows && session.config.driver == .mysql && batch.records.count > 1
        self.init(
            line: batch.records.first?.line, lastLine: batch.records.last?.line,
            message: batch.error.localizedDescription,
            cause: batch.error.isCancellation ? .stopped
                : Self.isUnanswered(batch.error, on: session) ? .unanswered
                : isPartway ? .failedPartway(maximum: batch.records.count - 1) : .failed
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
