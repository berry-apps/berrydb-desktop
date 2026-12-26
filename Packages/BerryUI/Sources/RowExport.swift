import AppKit
import BerryCore
import BerryDriverKit
import Observation

/// A statement that reads every row behind a grid, and the session it runs
/// on. Built only for SQL this app wrote from a table, a filter that only
/// reads and a sort, or for an editor statement proven to be a read.
struct ExportQuery: Sendable {
    let sql: String
    let session: Session
    /// The values the loaded rows were read with.
    var parameters: [TypedParameter] = []

    /// DynamoDB bills what it reads, and a SELECT whose WHERE clause does not
    /// name a partition key reads the whole table
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.select.html).
    /// On a table with provisioned capacity that read also competes with the
    /// application's own.
    var needsBilledReadConfirmation: Bool {
        session.isProduction && session.config.driver == .dynamodb
    }

    /// The same rows with `columns` in the place of `*`. Nil for a statement
    /// that `SQLDialect.select` did not write.
    func reading(_ columns: String) -> ExportQuery? {
        let start = "SELECT * FROM "
        guard sql.hasPrefix(start) else { return nil }
        return ExportQuery(sql: "SELECT \(columns) FROM " + sql.dropFirst(start.count), session: session, parameters: parameters)
    }
}

/// The rows one export writes.
enum ExportRows {
    /// What the grid holds now.
    case loaded(ResultBuffer)
    /// Every row the query returns, read again without a row limit.
    case every(ExportQuery)
}

/// What can be exported from one grid. A grid holds at most the rows of the
/// automatic limit, so when more may exist and reading them again is safe,
/// `query` reads them all; otherwise it is nil, `loadedRowsOnlyReason` says
/// why, and only the loaded rows can be exported.
@MainActor
struct ExportSource {
    enum Kind {
        case table(isFiltered: Bool)
        case statement
    }

    let kind: Kind
    let buffer: ResultBuffer
    let query: ExportQuery?
    let loadedRowsOnlyReason: String?
    /// Whether the export sheet starts on every row rather than on the
    /// loaded ones.
    let offersEveryRowFirst: Bool
    /// The name of the table or of the query tab, for a format that names
    /// what it holds.
    var sheetName = ""

    func rows(everyRow: Bool) -> ExportRows {
        if everyRow, let query { return .every(query) }
        return .loaded(buffer)
    }

    /// The same source, which reads the table with `columns` when it reads it
    /// again. Nil where it cannot.
    func reading(_ columns: String) -> ExportSource? {
        guard let query = query?.reading(columns) else { return nil }
        return ExportSource(
            kind: kind, buffer: buffer, query: query, loadedRowsOnlyReason: loadedRowsOnlyReason,
            offersEveryRowFirst: offersEveryRowFirst, sheetName: sheetName
        )
    }
}

extension TableTabState {
    /// The table read again with the filter and the sort the grid was loaded
    /// with, or only the loaded rows when that filter does more than read.
    ///
    /// The filter is text the user wrote, so it can carry a second statement
    /// or a call that changes something. The rest of the statement is this
    /// app's own and needs no check, and the grid already ran the whole of
    /// it on this engine, so the classifier for that engine is enough here;
    /// the proof an editor statement needs would also refuse `LIKE '50\%'`
    /// on MySQL.
    func exportSource(session: Session?) -> ExportSource {
        let isFiltered = loadedFilter != nil
        guard let session else {
            return ExportSource(
                kind: .table(isFiltered: isFiltered), buffer: buffer, query: nil,
                loadedRowsOnlyReason: L("This tab has no open connection, so only the rows shown can be exported."),
                offersEveryRowFirst: false, sheetName: object.ref.name
            )
        }
        let sql = session.dialect.select(
            from: object.ref,
            whereClause: loadedFilter, orderBy: loadedSort, limit: nil
        )
        let onlyReads = !isFiltered
            || DangerGuard.classify(sql, driver: session.config.driver).allSatisfy { $0.effect == .read }
        return ExportSource(
            kind: .table(isFiltered: isFiltered), buffer: buffer,
            query: onlyReads ? ExportQuery(sql: sql, session: session.requiring(database: object.catalog)) : nil,
            loadedRowsOnlyReason: onlyReads
                ? nil
                : L("The filter may do more than read, so it is not run again. Only the rows shown can be exported."),
            offersEveryRowFirst: onlyReads, sheetName: object.ref.name
        )
    }
}

extension EditorResult {
    /// The statement run again without the automatic limit, only when it is
    /// proven to read and nothing else (`SQLReadProof`) and `session` is the
    /// one it ran on. The classifier behind write prompts is not enough
    /// here: off production it lets text it cannot read for certain run
    /// without asking, and an export must never repeat a write.
    func exportSource(session: Session?, sheetName: String = "") -> ExportSource {
        let reason: String?
        if origin == .plan {
            // Where the server is switched to showing plans, the text is the
            // explained statement, and running it would return its rows.
            reason = L("A query plan is not requested again. Only the loaded rows can be exported.")
        } else if let session, session.id == sessionID {
            reason = SQLReadProof.isPortablyReadOnly(sql, driver: session.config.driver)
                ? nil
                : L("This statement is not proven to only read, so it is not run again. Only the loaded rows can be exported.")
        } else {
            reason = L("This result did not come from the current connection, so only the loaded rows can be exported.")
        }
        let query = reason == nil ? session.map {
            ExportQuery(sql: sql, session: $0.requiring(database: buffer.stats?.database), parameters: parameters)
        } : nil
        return ExportSource(
            kind: .statement, buffer: buffer, query: query, loadedRowsOnlyReason: reason,
            offersEveryRowFirst: query != nil && mayHaveMoreRows, sheetName: sheetName
        )
    }
}

extension EditorResult {
    /// Whether the statement may return more rows than the grid holds: it
    /// has not finished, rows were left out for their size, or as many came
    /// as the automatic limit allows.
    var mayHaveMoreRows: Bool {
        let stoppedAtLimit = rowLimit.map { buffer.rowCount >= $0 } ?? false
        return buffer.state != .complete || buffer.isCutShort || stoppedAtLimit
    }
}

extension WorkbookExportError {
    /// What stopped the export, what became of the file, and another way.
    var message: String {
        switch self {
        case .tooManyColumns(let count):
            L("The result has \(count) columns, and a sheet holds 16,384. Nothing was written. Export as CSV or JSON instead.")
        case .tooManyRows:
            L("The result has more rows than the 1,048,575 that fit on a sheet under the column names. Nothing was written. Export as CSV or JSON instead.")
        case .cellTooLong(let column, let row, let length):
            L("Row \(row) of “\(column)” holds \(length) characters, and a cell holds 32,767. Nothing was written. Export as CSV or JSON instead.")
        case .tooLarge:
            L("The result is larger than the 4 GB a workbook can be. Nothing was written. Export as CSV or JSON instead.")
        }
    }
}

/// Where an export goes and how it is written.
struct ExportDestination {
    let url: URL
    let format: ExportFormat
}

/// Some rows were loaded or saved after `SET time_zone`. An SQL file names one
/// time zone for all of its times.
struct MixedTimeZonesError: LocalizedError {
    var errorDescription: String? {
        L("Nothing was exported: the rows shown may come from more than one time zone, and an SQL file can name only one. Reload the rows and export them again.")
    }
}

/// One export at a time, with its progress and a way to stop it.
@MainActor
@Observable
final class ExportRun {
    typealias BilledReadConfirmation = @MainActor (ExportQuery) async -> Bool

    enum State: Equatable {
        case idle
        case running(rowsWritten: Int)
        case finished(rowCount: Int)
        case cancelled
        case failed(String)
    }

    private(set) var state: State = .idle
    /// The columns in which the finished export wrote a number or a date as
    /// text (`ExportOutcome`).
    private(set) var columnsWrittenAsText: [String] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let confirmBilledRead: BilledReadConfirmation

    init(confirmBilledRead: @escaping BilledReadConfirmation = BilledReadAlert.confirm) {
        self.confirmBilledRead = confirmBilledRead
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    func start(_ rows: ExportRows, to destination: ExportDestination) {
        guard !isRunning else { return }
        state = .running(rowsWritten: 0)
        columnsWrittenAsText = []
        task = Task {
            do {
                let outcome = try await write(rows, to: destination)
                columnsWrittenAsText = outcome.columnsWrittenAsText
                state = .finished(rowCount: outcome.rowCount)
            } catch let error as WorkbookExportError {
                state = .failed(error.message)
            } catch is CancellationError {
                state = .cancelled
            } catch DriverError.cancelled {
                state = .cancelled
            } catch {
                // A driver can report the cancelled statement with an error
                // of its own.
                state = Task.isCancelled ? .cancelled : .failed(error.localizedDescription)
            }
        }
    }

    /// Stops the export by ending its stream, which is how a driver learns
    /// that the reader is gone. The PostgreSQL, MySQL, SQL Server and SQLite
    /// drivers then cancel the statement on the server, and the DynamoDB
    /// driver asks for no further page.
    func cancel() { task?.cancel() }

    func waitUntilFinished() async { await task?.value }

    private func write(_ rows: ExportRows, to destination: ExportDestination) async throws -> ExportOutcome {
        switch rows {
        case .loaded(let buffer):
            // Only a table with a TIMESTAMP has an opening that names its zone.
            if case .sqlInsert(_, _, _, _, let rules) = destination.format, !rules.opening.isEmpty, buffer.timestampZones.count > 1 {
                throw MixedTimeZonesError()
            }
            return try await ExportEngine.outcome(
                ofExporting: buffer.columns, rows: buffer.rows, to: destination.url, format: destination.format
            )
        case .every(let query):
            if query.needsBilledReadConfirmation, await !confirmBilledRead(query) { throw CancellationError() }
            return try await ExportEngine.outcome(
                ofExporting: QueryService.execute(
                    query.sql, on: query.session, autoLimit: nil, recordHistory: false, parameters: query.parameters
                ),
                to: destination.url, format: destination.format,
                onProgress: { rowCount in
                    Task { @MainActor in self.report(rowCount) }
                }
            )
        }
    }

    /// A progress report can arrive after the end of the export it is about.
    private func report(_ rowCount: Int) {
        guard case .running(let shown) = state, rowCount > shown else { return }
        state = .running(rowsWritten: rowCount)
    }
}

/// Asks before an export that reads a whole table the provider bills for.
@MainActor
enum BilledReadAlert {
    static func confirm(_ query: ExportQuery) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Read the whole table on production?")
        alert.informativeText = L("This export reads every item the query covers on “\(query.session.displayName)” and uses its read capacity, which DynamoDB bills. On a table with provisioned capacity it can also slow down your application.")
        alert.addButton(withTitle: L("Read and Export"))
        alert.addButton(withTitle: L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
