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
/// there the failure names the lines of the whole batch instead.
///
/// One approval covers every statement of an import, the replay included,
/// and none of them reaches the query history: they hold the file's rows, and
/// the assistant can read the history.
public enum CSVImporter {
    public struct ColumnMapping: Sendable, Equatable {
        public let csvIndex: Int
        public let tableColumn: String
        /// The type the catalog names for the column, by which `ColumnText`
        /// reads a field; with nil every field is sent as text.
        public let catalogType: String?
        public init(csvIndex: Int, tableColumn: String, catalogType: String? = nil) {
            self.csvIndex = csvIndex
            self.tableColumn = tableColumn
            self.catalogType = catalogType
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
        /// that failed when the row is not known.
        public let line: Int
        /// The line the last row of that batch starts on; equal to `line`
        /// when the row is known.
        public let lastLine: Int
        public let message: String

        public init(line: Int, lastLine: Int? = nil, message: String) {
            self.line = line
            self.lastLine = lastLine ?? line
            self.message = message
        }
    }

    public struct Result: Sendable, Equatable {
        /// The rows now in the table. With a `failure` it is more than 0
        /// only on an engine without transactions, which kept the batches
        /// before the failed one.
        public let insertedRows: Int
        public let failure: Failure?
    }

    /// The bytes of text one `INSERT` takes from the file, the bound of a SQL
    /// export (`SQLInsertRowEncoder.batchByteLimit`). A server refuses a
    /// statement above its own limit, and then no line of the file is to
    /// blame.
    public static let batchByteLimit = 4 * 1024 * 1024

    /// The records from `start` that go into one `INSERT`: at most `size`, and
    /// no more text than `byteLimit`, except for a single longer record.
    private static func batch(
        of records: [CSVParser.Record], from start: Int, size: Int, byteLimit: Int, mapping: [ColumnMapping]
    ) -> ArraySlice<CSVParser.Record> {
        var end = start
        var bytes = 0
        while end < records.count, end - start < size {
            let fields = records[end].fields
            for column in mapping where column.csvIndex < fields.count {
                bytes += fields[column.csvIndex].utf8.count
            }
            if bytes > byteLimit, end > start { break }
            end += 1
        }
        return records[start..<end]
    }

    /// One multi-row `INSERT` for `batch`, every field written by
    /// the dialect, so it takes the dialect's escaping.
    static func insertSQL(
        _ batch: some Collection<CSVParser.Record>,
        into table: TableRef,
        mapping: [ColumnMapping],
        treatEmptyAsNull: Bool,
        dialect: any SQLDialect
    ) -> String {
        let columns = mapping.map { dialect.quoteIdentifier($0.tableColumn) }.joined(separator: ", ")
        let types = mapping.map { ColumnText(catalogType: $0.catalogType) }
        let literals = mapping.map { dialect.literalWriter(to: $0.catalogType) }
        let tuples = batch.map { record in
            let values = mapping.indices.map { index in
                let csvIndex = mapping[index].csvIndex
                let value = csvIndex < record.fields.count ? record.fields[csvIndex] : ""
                if value.isEmpty, treatEmptyAsNull { return literals[index](.null) }
                // `import` refused the file if this is nil for any field.
                return literals[index](types[index].imported(value) ?? .text(value))
            }
            return "(" + values.joined(separator: ", ") + ")"
        }
        return "INSERT INTO \(dialect.qualifiedName(of: table)) (\(columns)) VALUES\n  "
            + tuples.joined(separator: ",\n  ")
    }

    /// Imports data records (header already stripped by the caller). Rows the
    /// server refuses are in the result. An error that no line caused, such
    /// as a refused COMMIT, is thrown, and so is a cancelled import that left
    /// nothing behind.
    ///
    /// Asks through `presenter` once, before anything is written, when the
    /// session's policy asks for it, and throws `DriverError.cancelled` when
    /// refused. `file` is what that question names; without one it names the
    /// table. Throws `IncompleteBinaryValue` before it asks. A batch ends at
    /// `batchSize` rows or `batchByteLimit`, whichever comes first.
    public static func `import`(
        records: [CSVParser.Record],
        into table: TableRef,
        mapping: [ColumnMapping],
        treatEmptyAsNull: Bool = true,
        batchSize: Int = 100,
        batchByteLimit: Int = CSVImporter.batchByteLimit,
        from file: SourceFile? = nil,
        on session: Session,
        presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async throws -> Result {
        guard !records.isEmpty, !mapping.isEmpty else {
            return Result(insertedRows: 0, failure: nil)
        }
        for column in mapping where BinaryText.isBinary(column.catalogType) {
            for record in records where column.csvIndex < record.fields.count {
                guard BinaryText.read(record.fields[column.csvIndex]) != .incomplete else {
                    throw IncompleteBinaryValue(line: record.line, column: column.tableColumn)
                }
            }
        }
        guard let authorization = try await QueryService.authorizeRowImport(
            from: file, rowCount: records.count, into: table, on: session, presenter: presenter
        ) else { throw DriverError.cancelled }
        return try await importRows(
            records, into: table, mapping: mapping, treatEmptyAsNull: treatEmptyAsNull, batchSize: batchSize,
            batchByteLimit: batchByteLimit, on: session, authorization: authorization
        )
    }

    /// Imports `records` under `authorization`, which ends with the import.
    static func importRows(
        _ records: [CSVParser.Record],
        into table: TableRef,
        mapping: [ColumnMapping],
        treatEmptyAsNull: Bool,
        batchSize: Int,
        batchByteLimit: Int = CSVImporter.batchByteLimit,
        on session: Session,
        authorization: WriteAuthorization
    ) async throws -> Result {
        defer { authorization.finish() }
        let session = session.requiring(database: table.catalog)

        @Sendable func insertSQL(_ batch: ArraySlice<CSVParser.Record>) -> String {
            Self.insertSQL(
                batch, into: table, mapping: mapping, treatEmptyAsNull: treatEmptyAsNull, dialect: session.dialect
            )
        }

        let size = max(1, batchSize)
        let options = TransactionScope.Options(recordHistory: false, authorization: authorization, work: .csvImport)
        let outcome = try await TransactionScope.run(on: session, options: options) { runner -> (FailedBatch?, TransactionScope.End) in
            var index = 0
            while index < records.count {
                let batch = Self.batch(of: records, from: index, size: size, byteLimit: batchByteLimit, mapping: mapping)
                do {
                    try await runner.run(insertSQL(batch))
                } catch {
                    return (FailedBatch(records: batch, error: error), .rollback)
                }
                index += batch.count
            }
            return (nil, .commit)
        }
        guard let failed = outcome.value else { return Result(insertedRows: records.count, failure: nil) }
        guard outcome.isAtomic else {
            return Result(insertedRows: failed.records.startIndex, failure: Failure(failed.records, failed.error))
        }
        // A replay finds the line the server refuses; no line caused this.
        if case .databaseChanged? = failed.error as? DriverError { throw failed.error }
        if failed.error.isCancellation { throw failed.error }
        let failure = try await pinpoint(failed, insertSQL: insertSQL, on: session, options: options)
        return Result(insertedRows: 0, failure: failure)
    }

    /// The batch an import stopped at, and why.
    private struct FailedBatch: Sendable {
        let records: ArraySlice<CSVParser.Record>
        let error: any Error
    }

    /// Replays a failed batch one record at a time to find the exact source
    /// line that errors; the transaction it runs in is always rolled back.
    /// Throws only `OpenTransactionLost`, since the replay can then have cost
    /// the user more than the import.
    private static func pinpoint(
        _ batch: FailedBatch, insertSQL: @Sendable (ArraySlice<CSVParser.Record>) -> String, on session: Session,
        options: TransactionScope.Options
    ) async throws -> Failure {
        var found: Failure?
        do {
            found = try await TransactionScope.run(on: session, options: options) { runner -> (Failure?, TransactionScope.End) in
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
            found = nil
        }
        // No single row fails when only the batch trips a constraint; the
        // batch's own error and lines then say what is known.
        return found ?? Failure(batch.records, batch.error)
    }
}

extension CSVImporter.Failure {
    /// The failure of `records` as a whole.
    fileprivate init(_ records: ArraySlice<CSVParser.Record>, _ error: any Error) {
        self.init(
            line: records.first?.line ?? 0, lastLine: records.last?.line, message: error.localizedDescription
        )
    }
}
