import BerryDriverKit
import Foundation

/// CSV → table import. Maps source columns
/// to table columns, generates batched multi-row INSERTs through the single
/// SQL path, and runs the whole import in one transaction: any error rolls
/// everything back and is reported against the offending source line.
///
/// The happy path is batched for speed; on a batch error the importer replays
/// that batch row-by-row in a throwaway transaction to pinpoint the exact
/// failing line before returning.
public enum CSVImporter {
    public struct ColumnMapping: Sendable, Equatable {
        public let csvIndex: Int
        public let tableColumn: String
        public init(csvIndex: Int, tableColumn: String) {
            self.csvIndex = csvIndex
            self.tableColumn = tableColumn
        }
    }

    public struct Failure: Sendable, Equatable {
        public let line: Int
        public let message: String
    }

    public struct Result: Sendable, Equatable {
        public let insertedRows: Int
        public let failure: Failure?
    }

    /// One multi-row `INSERT` for `batch`, every field written by
    /// `dialect.literal`, so it takes the dialect's escaping.
    static func insertSQL(
        _ batch: some Collection<CSVParser.Record>,
        into table: TableRef,
        mapping: [ColumnMapping],
        treatEmptyAsNull: Bool,
        dialect: any SQLDialect
    ) -> String {
        let columns = mapping.map { dialect.quoteIdentifier($0.tableColumn) }.joined(separator: ", ")
        let tuples = batch.map { record in
            let values: [BerryValue] = mapping.map { column in
                let value = column.csvIndex < record.fields.count ? record.fields[column.csvIndex] : ""
                return value.isEmpty && treatEmptyAsNull ? .null : .text(value)
            }
            return "(" + values.map(dialect.literal).joined(separator: ", ") + ")"
        }
        return "INSERT INTO \(dialect.qualifiedName(of: table)) (\(columns)) VALUES\n  "
            + tuples.joined(separator: ",\n  ")
    }

    /// Imports data records (header already stripped by the caller).
    public static func `import`(
        records: [CSVParser.Record],
        into table: TableRef,
        mapping: [ColumnMapping],
        treatEmptyAsNull: Bool = true,
        batchSize: Int = 100,
        on session: Session
    ) async throws -> Result {
        guard !records.isEmpty, !mapping.isEmpty else {
            return Result(insertedRows: 0, failure: nil)
        }
        let dialect = session.dialect
        let useTransaction = session.capabilities.transactions

        func insertSQL(_ batch: ArraySlice<CSVParser.Record>) -> String {
            Self.insertSQL(batch, into: table, mapping: mapping, treatEmptyAsNull: treatEmptyAsNull, dialect: dialect)
        }

        func run(_ sql: String) async throws {
            for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
        }

        let size = max(1, batchSize)
        let begin = dialect.beginTransactionSQL()
        if useTransaction { try await run(begin) }
        var index = 0
        do {
            while index < records.count {
                let batch = records[index..<min(index + size, records.count)]
                try await run(insertSQL(batch))
                index += batch.count
            }
            if useTransaction { try await run("COMMIT") }
            return Result(insertedRows: records.count, failure: nil)
        } catch {
            if useTransaction { try? await run("ROLLBACK") }
            let failedBatch = records[index..<min(index + size, records.count)]
            let failure = await pinpoint(
                failedBatch, insertSQL: insertSQL, run: run,
                useTransaction: useTransaction, begin: begin, fallback: error
            )
            return Result(insertedRows: 0, failure: failure)
        }
    }

    /// Replays a failed batch one record at a time to find the exact source
    /// line that errors; the throwaway transaction is always rolled back.
    /// `begin` is the dialect's statement that opens that transaction.
    private static func pinpoint(
        _ batch: ArraySlice<CSVParser.Record>,
        insertSQL: (ArraySlice<CSVParser.Record>) -> String,
        run: (String) async throws -> Void,
        useTransaction: Bool,
        begin: String,
        fallback: Error
    ) async -> Failure {
        if useTransaction { try? await run(begin) }
        var found: Failure?
        for record in batch {
            do {
                try await run(insertSQL(ArraySlice([record])))
            } catch {
                found = Failure(line: record.line, message: error.localizedDescription)
                break
            }
        }
        if useTransaction { try? await run("ROLLBACK") }
        // Could not reproduce per-row (e.g. a constraint only the batch trips):
        // report the batch's first line with the original error.
        return found ?? Failure(line: batch.first?.line ?? 0, message: fallback.localizedDescription)
    }
}
