import BerryDriverKit
import Foundation
import Synchronization

/// Runs one statement for real to learn where its time goes, and undoes it: on
/// a connection opened for this one run, inside a transaction that is rolled
/// back whatever happens, after which the connection is closed. Nothing of it
/// enters the history, and nothing is tried a second time.
///
/// The text that is sent passes the write gate as any other statement does
/// (`QueryService.execute`), so measuring needs the approval that running
/// needs, and a connection that takes no writes measures none.
public struct StatementMeasurement: Sendable {
    public let statement: String
    /// Anything that is not proven to be a read.
    public let isWrite: Bool
    /// What the session holds and the connection of the run will not see.
    public let unseen: Unseen
    /// MySQL finds the rows and does not change them, so it reports neither the
    /// time of the change nor its errors, and fires no trigger (observed on
    /// 8.4.13, 9.7.4 and 26.10.0). MariaDB changes them.
    public var leavesOutTheChange: Bool { isWrite && text.hasPrefix("EXPLAIN ANALYZE FORMAT=JSON") }
    /// The one text that is approved and sent.
    let text: String
    let format: PlanFormat
    /// Switches the connection to answering with what it measured.
    let setup: [String]
    /// The values of the parameters in `statement`. They go to the server
    /// apart from `text`.
    var binding: [TypedParameter] = []

    public struct Unseen: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let openTransaction = Unseen(rawValue: 1)
        /// Temporary tables and settings.
        public static let sessionState = Unseen(rawValue: 2)
    }

    public static let defaultLimit: Duration = .seconds(60)
    /// How long opening the connection and setting it up may take.
    package static let patience: Duration = .seconds(15)

    /// Whether the engine measures statements at all. SQLite and libSQL
    /// estimate only.
    public static func isAvailable(on driver: DriverID) -> Bool { [.postgres, .mysql, .sqlserver].contains(driver) }
}

/// Why a statement is not measured. It did not run.
public enum MeasurementRefused: Error, Sendable, Equatable {
    /// SQLite and libSQL.
    case onlyEstimates
    case notOneStatement
    /// Only statements that read or change rows are measured.
    case otherStatement
    /// It asks for a plan by itself.
    case asksForPlan
    /// Servers may read the text in more than one way.
    case unclear
    /// It calls something whose effect no rollback takes back.
    case actsOutside
    /// It holds EXEC, and a rollback undoes only what the procedure did in the
    /// database.
    case runsProcedure
    /// It changes something with a name of four parts, on SQL Server a table
    /// of another server.
    case otherServer
    /// MySQL measures no INSERT.
    case insertOnMySQL
    /// MariaDB measures with `ANALYZE`, and `StatementParameters` gives no
    /// values to a statement that begins with that word.
    case parametersOnMariaDB
    /// MySQL measures an UPDATE or DELETE only when it names several tables.
    case oneTableOnMySQL
    case needsNewerServer(version: String)
    /// Its engine has no transactions, so a change of it would stay.
    case tableWithoutTransactions(String)
    /// It is kept outside the database, by something that may have no
    /// transactions.
    case foreignTable(String)
    /// Which tables are behind it is not looked up.
    case view(String)
}

/// How a run ended that has no plan to show, when it was not the statement
/// that failed.
public enum MeasurementEnded: Error, Sendable, Equatable {
    /// The user stopped it, and it was rolled back.
    case stopped
    /// The user stopped it before it was sent.
    case neverSent
    case timeLimit(Duration)
    /// No connection was to be had in time, so nothing was sent.
    case noConnection
    /// The connection was lost while the statement ran, so what became of it
    /// is not known.
    case lost
    /// A write ended without a plan, and the server did not confirm that it
    /// was undone. `cause` is the error of the statement, if it had one.
    case notUndone(Unconfirmed, cause: String?)
}

/// Why it is not known that the changes of a measured statement are undone.
public enum Unconfirmed: Error, Sendable, Equatable {
    /// What the server answered to the rollback.
    case refused(String)
    case connectionLost
    /// A trigger committed them.
    case committed
    /// They are undone, but not by the rollback at the end, so what a trigger
    /// did after that is not.
    case endedEarly
    /// The server undid only a part, for the reason it gave.
    case partly(String)
    /// The server was still at it when the user stopped waiting.
    case notWaitedFor
}

/// What a run gave.
package struct MeasuredStatement: Sendable {
    package var plan: RawPlan
    /// Nil once the changes are undone, and for a read.
    package var unconfirmed: Unconfirmed?

    package init(plan: RawPlan, unconfirmed: Unconfirmed? = nil) {
        self.plan = plan
        self.unconfirmed = unconfirmed
    }
}

/// What a run is ended with, by the user or by its time limit.
public final class MeasurementStop: Sendable {
    fileprivate enum Reason { case user, timeLimit, isOver }

    let run = StatementRun()
    private let asked = FirstAnswer<Reason>()
    private let taken = Mutex<Reason?>(nil)
    private let left = FirstAnswer<Void>()
    private let hasLeft = Atomic(false)
    /// How the statement ended, once it did.
    fileprivate let result = Mutex<Result<RawPlan, any Error>?>(nil)

    public init() {}

    /// Ends the statement on the server. The run then ends once it was rolled
    /// back, or at once when nothing was sent, and the answer is false then.
    @discardableResult
    public func stop() -> Bool {
        ask(.user)
        return wasSent
    }

    public var wasSent: Bool { !run.isUnsent }

    fileprivate func ask(_ reason: Reason) {
        let isFirst = taken.withLock { current in
            guard current == nil else { return false }
            current = reason
            return true
        }
        guard isFirst else { return }
        if reason != .isOver { _ = run.stop() }
        asked.give(reason)
        // Nothing to undo, so nothing to wait for.
        if !wasSent { left.give(()) }
    }

    fileprivate var reason: Reason? { taken.withLock { $0 } }

    /// Ends the wait for a server that takes long to undo the statement. It
    /// goes on by itself.
    public func leave() {
        hasLeft.store(true, ordering: .sequentiallyConsistent)
        left.give(())
    }

    public var isLeft: Bool { hasLeft.load(ordering: .sequentiallyConsistent) }

    fileprivate func end() {
        ask(.isOver)
        left.give(())
    }

    fileprivate func waitUntilLeft() async { await left.value() }

    /// Whether the statement was told to end at `limit`.
    fileprivate func reaches(_ limit: Duration) async -> Bool {
        if await boundedAnswer(within: limit, of: { await self.asked.value() }) == nil { ask(.timeLimit) }
        return reason == .timeLimit
    }
}

// MARK: - Before the run

extension StatementMeasurement {
    /// Looks at `statement` and at the tables it names. Throws
    /// `MeasurementRefused` for one that cannot be measured, or not undone,
    /// and an error for one with a parameter that `binding` has no value for.
    public static func prepare(
        _ statement: String, binding: [TypedParameter] = [], on session: Session
    ) async throws -> StatementMeasurement {
        let driver = session.config.driver
        let isWrite = try check(statement, driver: driver)
        let filled = Set(binding.map(\.name))
        for use in StatementParameters.uses(in: statement, driver: driver) where !filled.contains(use.name) {
            throw ParameterMissing(name: use.name)
        }
        var unseen: Unseen = []
        let tracker = SessionStateTracker.shared
        let state = tracker.state(for: session.id)
        if state.hasOpenTransaction || state.isAutocommitOff { unseen.insert(.openTransaction) }
        let holdsState = driver == .postgres
            ? state.hasSessionLocalState : tracker.holdsMoreThanItsDatabase(sessionID: session.id)
        if holdsState || tracker.hasChangedSettings(sessionID: session.id) { unseen.insert(.sessionState) }

        func measurement(_ text: String, _ format: PlanFormat, setup: [String] = []) -> StatementMeasurement {
            StatementMeasurement(
                statement: statement, isWrite: isWrite, unseen: unseen, text: text, format: format, setup: setup,
                binding: binding
            )
        }
        switch driver {
        case .postgres:
            if isWrite { try await checkTables(of: statement, on: session) }
            let request = PlanRequest(statement: statement, kind: .actual, detail: .structured)
            return measurement(try session.dialect.planSteps(for: request).plan, .postgresJSON)
        case .sqlserver:
            if isWrite { try await checkTables(of: statement, on: session) }
            // The server answers with the rows of the statement and then with
            // its plan
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-statistics-xml-transact-sql).
            return measurement(statement, .sqlServerShowplanXML, setup: ["SET STATISTICS XML ON"])
        case .mysql:
            let version = try await value(of: "SELECT VERSION()", on: session)
            let isMariaDB = version.lowercased().contains("mariadb")
            if isMariaDB, !binding.isEmpty { throw MeasurementRefused.parametersOnMariaDB }
            if !isMariaDB { try checkMySQL(statement, version: version) }
            if isWrite { try await checkTables(of: statement, on: session) }
            // https://mariadb.com/kb/en/analyze-format-json/
            if isMariaDB { return measurement("ANALYZE FORMAT=JSON \(statement)", .mysqlJSON) }
            return measurement(
                "EXPLAIN ANALYZE FORMAT=JSON \(statement)", .mysqlJSON, setup: ["SET explain_json_format_version = 2"]
            )
        default:
            throw MeasurementRefused.onlyEstimates
        }
    }

    /// Whether `prepare` would let `statement` through, as far as its text and
    /// the version of the server tell. False while the version matters and is
    /// not known.
    public static func mayMeasure(_ statement: String, driver: DriverID, version: String?) -> Bool {
        guard (try? check(statement, driver: driver)) != nil else { return false }
        guard driver == .mysql else { return true }
        guard let version else { return false }
        return version.lowercased().contains("mariadb") || (try? checkMySQL(statement, version: version)) != nil
    }

    /// Whether `statement` is anything but a proven read. Told from its text
    /// alone, so what a function of the database does is not known.
    static func check(_ statement: String, driver: DriverID) throws -> Bool {
        guard isAvailable(on: driver) else { throw MeasurementRefused.onlyEstimates }
        guard !PlanReader.isExplain(statement, driver: driver) else { throw MeasurementRefused.asksForPlan }
        let (readings, areProven) = SQLLexer.readings(statement, driver: driver)
        var steps = 0
        guard areProven, !readings.contains(where: { SQLStatementClassifier.isAmbiguous($0, driver: driver, steps: &steps) })
        else { throw MeasurementRefused.unclear }
        for reading in readings {
            let statements = reading.statements.filter { $0.tokens.contains { $0.kind != .punctuation(";") } }
            guard statements.count == 1 else { throw MeasurementRefused.notOneStatement }
        }
        if driver == .sqlserver, runsProcedure(readings[0]) { throw MeasurementRefused.runsProcedure }
        let leads: Set = ["SELECT", "INSERT", "UPDATE", "DELETE", "MERGE"]
        guard let query = SingleQuery(statement, driver: driver, leads: leads) else {
            throw MeasurementRefused.otherStatement
        }
        if driver == .sqlserver, query.mayLeadOn { throw MeasurementRefused.notOneStatement }
        // `SELECT … INTO` makes a table or a file.
        let changesRows = query.words.contains { ["INSERT", "MERGE"].contains($0) }
        guard changesRows || !query.words.contains("INTO") else { throw MeasurementRefused.otherStatement }
        for reading in readings where SQLReadProof.mayActOutside(reading, driver: driver, besidesNextValue: true) {
            throw MeasurementRefused.actsOutside
        }
        for operation in DangerGuard.classify(statement, driver: driver) {
            switch operation.effect {
            // A call with an effect of its own is let through above.
            case .read, .lockingRead, .dataWrite, .serverSideEffect: continue
            default: throw MeasurementRefused.otherStatement
            }
        }
        let isWrite = !SQLReadProof.isReadOnly(readings, driver: driver)
        if isWrite, driver == .sqlserver, namesFourParts(readings[0]) { throw MeasurementRefused.otherServer }
        return isWrite
    }

    /// Both words are reserved, so neither is a name without delimiters
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql).
    private static func runsProcedure(_ reading: SQLLexResult) -> Bool {
        reading.statements.flatMap(\.tokens).contains {
            $0.kind == .word && ["EXEC", "EXECUTE"].contains($0.text(in: reading.text).uppercased())
        }
    }

    /// `server.database.schema.table`, where the parts in the middle can be
    /// left out
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/transact-sql-syntax-conventions-transact-sql#multipart-names).
    private static func namesFourParts(_ reading: SQLLexResult) -> Bool {
        reading.statements.contains { statement in
            var dots = 0, wasName = false
            for token in statement.tokens {
                switch token.kind {
                case .punctuation("."):
                    dots += 1
                    wasName = false
                case .word, .quotedIdentifier:
                    if wasName { dots = 0 }
                    wasName = true
                default:
                    dots = 0
                    wasName = false
                }
                if dots == 3 { return true }
            }
            return false
        }
    }

    /// MySQL measures what its iterators run: reads, and an UPDATE or DELETE
    /// of several tables. It answers for an INSERT with a plan without
    /// numbers, and for the others with an error text (observed on 8.4.13,
    /// 9.7.4 and 26.10.0). 8.3 was the first version with a measured plan in
    /// JSON
    /// (https://dev.mysql.com/doc/refman/8.3/en/explain.html#explain-analyze).
    static func checkMySQL(_ statement: String, version: String) throws {
        let numbers = version.split(whereSeparator: { !$0.isNumber }).prefix(2).compactMap { Int($0) }
        guard numbers.count == 2, (numbers[0], numbers[1]) >= (8, 3) else {
            throw MeasurementRefused.needsNewerServer(version: version)
        }
        guard let words = SingleQuery(statement, driver: .mysql, leads: ["SELECT", "INSERT", "UPDATE", "DELETE"])?.words
        else { throw MeasurementRefused.otherStatement }
        guard let lead = words.first(where: ["SELECT", "INSERT", "UPDATE", "DELETE"].contains) else { return }
        if lead == "INSERT" { throw MeasurementRefused.insertOnMySQL }
        guard lead != "SELECT" else { return }
        let tables = words.drop { $0 != lead }.prefix { $0 != "SET" && $0 != "WHERE" }
        let several: Set = [",", "JOIN", "STRAIGHT_JOIN", "USING"]
        guard tables.contains(where: several.contains) else { throw MeasurementRefused.oneTableOnMySQL }
    }

    /// Refuses a write that names a table whose changes may stay, or a view of
    /// MySQL. Every name in the text is looked up, so a table that is only
    /// read counts as well. A table that a trigger writes to is not found.
    private static func checkTables(of statement: String, on session: Session) async throws {
        let driver = session.config.driver
        let tokens = SQLLexer.lex(statement, driver: driver).statements.flatMap(\.tokens)
        let names = Set(tokens.flatMap { token -> [String] in
            let text = token.text(in: statement)
            switch token.kind {
            case .word: return driver == .postgres ? [text.lowercased()] : [text]
            // A name under ANSI_QUOTES.
            case .string where text.hasPrefix("\""): return [SQLStatementClassifier.unquoted(text)]
            case .quotedIdentifier: return [SQLStatementClassifier.unquoted(text)]
            default: return []
            }
        })
        let list = names.sorted().map(session.dialect.stringLiteral).joined(separator: ", ")
        guard !list.isEmpty else { return }
        // SQL Server before 2016 has no such tables. To name the view there is
        // an error, which can end the open transaction of the session.
        if driver == .sqlserver, try await value(of: "SELECT COUNT(OBJECT_ID('sys.external_tables'))", on: session) == "0" { return }
        let query = switch driver {
        // The changes of a table of `postgres_fdw` are undone with the
        // transaction
        // (https://www.postgresql.org/docs/current/postgres-fdw.html#POSTGRES-FDW-TRANSACTION-MANAGEMENT).
        case .postgres: """
            SELECT '2' || c.relname FROM pg_catalog.pg_class c JOIN pg_catalog.pg_foreign_table t ON t.ftrelid = c.oid \
            JOIN pg_catalog.pg_foreign_server s ON s.oid = t.ftserver JOIN pg_catalog.pg_foreign_data_wrapper w ON w.oid = s.srvfdw \
            LEFT JOIN pg_catalog.pg_proc p ON p.oid = w.fdwhandler \
            WHERE c.relname IN (\(list)) AND p.proname IS DISTINCT FROM 'postgres_fdw_handler' ORDER BY 1 LIMIT 1
            """
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-external-tables-transact-sql
        case .sqlserver: "SELECT TOP 1 '2' + name FROM sys.external_tables WHERE name IN (\(list)) ORDER BY name"
        default: """
            SELECT CONCAT(t.TABLE_TYPE = 'VIEW', t.TABLE_NAME) FROM information_schema.TABLES t \
            LEFT JOIN information_schema.ENGINES e ON e.ENGINE = t.ENGINE \
            WHERE (t.TABLE_SCHEMA = DATABASE() OR t.TABLE_SCHEMA IN (\(list))) AND t.TABLE_NAME IN (\(list)) \
            AND (t.TABLE_TYPE = 'VIEW' OR COALESCE(e.TRANSACTIONS, 'NO') <> 'YES') ORDER BY 1 LIMIT 1
            """
        }
        let found = try await value(of: query, on: session)
        let name = String(found.dropFirst())
        switch found.first {
        case nil: return
        case "1": throw MeasurementRefused.view(name)
        case "2": throw MeasurementRefused.foreignTable(name)
        default: throw MeasurementRefused.tableWithoutTransactions(name)
        }
    }

    /// The first cell of the answer, empty when there is none.
    private static func value(of query: String, on session: Session) async throws -> String {
        var value = ""
        let events = QueryService.execute(
            query, on: session, autoLimit: nil, recordHistory: false, isBackground: true
        )
        for try await event in events {
            if case .rows(let rows) = event, value.isEmpty { value = rows.first?.first?.displayString ?? "" }
        }
        return value
    }
}

// MARK: - The run

extension StatementMeasurement {
    /// The approval that `run` needs, asked for as for running the statement.
    /// Nil when it was refused.
    public func authorize(
        on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) async -> WriteAuthorization? {
        await QueryService.authorize([text], on: session, presenter: presenter)
    }

    /// Runs the statement for at most `limit` and rolls it back, which can take
    /// as long as the statement did and is waited for until `stop` leaves.
    /// `undoing` is called when that begins. Throws `MeasurementEnded`, or the
    /// error of the server when the statement itself failed and nothing of it
    /// is left. A test passes `driverType` for a scripted driver, and a longer
    /// `patience` because a busy machine can keep it waiting.
    package func run(
        on session: Session, limit: Duration = StatementMeasurement.defaultLimit, authorization: WriteAuthorization,
        stop: MeasurementStop = MeasurementStop(), undoing: @escaping @Sendable () -> Void = {},
        patience: Duration = StatementMeasurement.patience,
        driverType: @escaping @Sendable (DriverID) -> (any DatabaseDriver.Type)? = DriverRegistry.driverType
    ) async throws -> MeasuredStatement {
        defer { authorization.finish() }
        defer { stop.end() }
        let first = FirstAnswer<Result<MeasuredStatement, any Error>>()
        // Not cancelled with the caller. The connection stays open until the
        // server has answered: a ROLLBACK that is cut off can be told to stop
        // as any statement, and a MySQL connection that closes under one can
        // stop the process (`MySQLDriverConnection.close()`).
        Task {
            let connection: any DriverConnection
            do {
                connection = try await open(for: session, stop: stop, patience: patience, driverType: driverType)
            } catch {
                first.give(.failure(error))
                return
            }
            Task { if await stop.reaches(limit), stop.wasSent { undoing() } }
            let result = await capture(on: session, connection, authorization: authorization, stop: stop)
            stop.result.withLock { $0 = result }
            if stop.wasSent { undoing() }
            let unconfirmed = Self.isLost(result) ? nil : await undo(result, on: session, connection)
            first.give(Result { try conclude(result, unconfirmed, stop: stop, limit: limit) })
            await connection.close()
        }
        Task {
            await stop.waitUntilLeft()
            let result = stop.result.withLock { $0 } ?? .failure(DriverError.cancelled)
            first.give(Result { try conclude(result, stop.wasSent ? .notWaitedFor : nil, stop: stop, limit: limit) })
        }
        return try await first.value().get()
    }

    /// The server keeps a transaction for a proven read from writing, also
    /// through a function that the text calls. SQL Server has no such thing.
    private func begin(for session: Session) -> String {
        let begin = session.dialect.transactions.begin ?? "BEGIN"
        return isWrite || session.config.driver == .sqlserver ? begin : begin + " READ ONLY"
    }

    /// Sends the statement and keeps the plan of its answer, not its rows.
    private func capture(
        on session: Session, _ connection: any DriverConnection, authorization: WriteAuthorization, stop: MeasurementStop
    ) async -> Result<RawPlan, any Error> {
        var plan = RawPlan(format: format, columns: [], rows: [])
        var isPlan = false
        do {
            let events = QueryService.execute(
                text, on: session, autoLimit: nil, recordHistory: false, authorization: authorization, run: stop.run,
                via: StatementParameters.runner(on: connection, binding: binding, driver: session.config.driver)
            )
            for try await event in events {
                switch event {
                case .columns(let columns):
                    // The first plan is the one of the statement; those of
                    // its triggers come behind it (observed on SQL Server
                    // 2022).
                    isPlan = plan.rows.isEmpty && (format != .sqlServerShowplanXML || PlanReader.isShowplan(columns))
                    if isPlan { plan.columns = columns }
                case .rows(let rows):
                    if isPlan { plan.rows += rows }
                case .complete(let stats):
                    plan.duration = stats.duration
                }
            }
            // MySQL's answer for what it cannot measure after all.
            if format == .mysqlJSON, MySQLPlanReader.holdsNoPlan(plan) { return .failure(MeasurementRefused.oneTableOnMySQL) }
            return plan.rows.isEmpty ? .failure(PlanIncomplete()) : .success(plan)
        } catch {
            return .failure(error)
        }
    }

    private static func isLost(_ result: Result<RawPlan, any Error>) -> Bool {
        guard case .failure(let error) = result else { return false }
        return error.isLostConnection
    }

    /// Made in the transaction of the statement, so it is there afterwards only
    /// if that was committed.
    private static let mark = "#berrydb_measured"
    private static let savepoint = "berrydb_measured"

    /// A trigger of SQL Server can end the transaction either way, and the
    /// server answers with error 3609 for both (observed on SQL Server 2022).
    private func marksTransaction(of session: Session) -> Bool {
        isWrite && session.dialect.transactions.stateQuery != nil
    }

    /// Rolls the transaction back. Nil once its changes are known to be gone.
    private func undo(
        _ result: Result<RawPlan, any Error>, on session: Session, _ connection: any DriverConnection
    ) async -> Unconfirmed? {
        let transactions = session.dialect.transactions, isMarked = marksTransaction(of: session)
        let mayWarn = isWrite && session.config.driver == .mysql
        var isWhole = false, isKnown = true
        // A deadlock rolls back within the statement, and MariaDB warns there
        // and not again after our ROLLBACK.
        var kept: String?
        if mayWarn, case .failure = result {
            do { kept = try await Self.keptChanges(on: connection) } catch { isKnown = false }
        }
        do {
            if await !Self.hasEnded(transactions, on: connection) {
                // Fails in a transaction that a trigger began after it had
                // ended the first one. The server reports no error for such a
                // trigger (observed on SQL Server 2022).
                if isMarked, let toSavepoint = transactions.rollbackToSavepoint(Self.savepoint) {
                    isWhole = (try? await Self.send(toSavepoint, on: connection)) != nil
                }
                // With XACT_ABORT on, which a server can set for every
                // session, that failure ends the transaction, and ROLLBACK
                // would be refused
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql).
                var isOver = false
                if isMarked, !isWhole { isOver = await Self.hasEnded(transactions, on: connection) }
                if !isOver { try await Self.send(transactions.rollback ?? "ROLLBACK", on: connection) }
            }
            if isMarked { return await outcome(isWhole: isWhole, on: connection) }
            if mayWarn, kept == nil { kept = try await Self.keptChanges(on: connection) }
            return kept.map(Unconfirmed.partly) ?? (isKnown ? nil : .refused(""))
        } catch {
            // What stays for certain is worth more than how the ROLLBACK ended.
            if let kept { return .partly(kept) }
            if error.isLostConnection { return .connectionLost }
            // Refused because nothing is open any longer. While something is,
            // the mark is there and says nothing.
            if isMarked, await Self.hasEnded(transactions, on: connection) {
                return await outcome(isWhole: isWhole, on: connection)
            }
            return .refused(QueryFailure(error).message)
        }
    }

    private static func hasEnded(_ transactions: TransactionDialect, on connection: any DriverConnection) async -> Bool {
        await transactions.hasEnded(asking: { connection.execute($0) })
    }

    /// Without the savepoint the transaction ended before. After that a
    /// trigger goes on, and what it does then stays
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/rollback-transaction-transact-sql#remarks).
    /// The error does not tell whether it did something.
    private func outcome(isWhole: Bool, on connection: any DriverConnection) async -> Unconfirmed? {
        switch await firstNumber(of: connection.execute("SELECT COUNT(OBJECT_ID('tempdb..\(Self.mark)'))")) {
        case 0: isWhole ? nil : .endedEarly
        case nil: isWhole ? nil : .refused("")
        default: .committed
        }
    }

    /// What MySQL and MariaDB warn of after a ROLLBACK when tables without
    /// transactions were changed too, as by a trigger. The rollback itself
    /// succeeds
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html#error_er_warning_not_complete_rollback).
    private static func keptChanges(on connection: any DriverConnection) async throws -> String? {
        for try await event in connection.execute("SHOW WARNINGS") {
            guard case .rows(let rows) = event else { continue }
            for row in rows where row.count > 2 && row[1].displayString == "1196" { return row[2].displayString }
        }
        return nil
    }

    private func conclude(
        _ result: Result<RawPlan, any Error>, _ unconfirmed: Unconfirmed?, stop: MeasurementStop, limit: Duration
    ) throws -> MeasuredStatement {
        if Self.isLost(result) { throw MeasurementEnded.lost }
        // A read has nothing to take back.
        let unconfirmed = isWrite ? unconfirmed : nil
        switch result {
        case .success(let plan): return MeasuredStatement(plan: plan, unconfirmed: unconfirmed)
        case .failure(let error):
            if let unconfirmed {
                throw MeasurementEnded.notUndone(unconfirmed, cause: error.isCancellation ? nil : QueryFailure(error).message)
            }
            guard error.isCancellation else { throw error }
            switch stop.reason {
            case .user: throw stop.wasSent ? MeasurementEnded.stopped : .neverSent
            case .timeLimit: throw MeasurementEnded.timeLimit(limit)
            // Somebody else ended it on the server.
            case .isOver, nil: throw error
            }
        }
    }

    private static func send(_ text: String, on connection: any DriverConnection) async throws {
        for try await _ in connection.execute(text) {}
    }

    /// A new connection in the database the session is in, set up and with the
    /// transaction begun. Closed again when `stop` was asked for meanwhile.
    private func open(
        for session: Session, stop: MeasurementStop, patience: Duration,
        driverType: @escaping @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    ) async throws -> any DriverConnection {
        var steps = setup + [begin(for: session)]
        if marksTransaction(of: session) {
            steps += ["CREATE TABLE \(Self.mark) (id int)", session.dialect.transactions.savepoint(Self.savepoint)].compactMap { $0 }
        }
        let config = session.effectiveConfig
        let database = session.requiredDatabase
            ?? (session.connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase
        guard let driver = driverType(config.driver) else { throw DriverError.notConnected }
        let opening = Task { () async throws -> any DriverConnection in
            let purpose = SideConnectionPurpose.plan
            let connection = try await OwnConnection.open(
                config, named: purpose.applicationName, role: purpose.ownRole,
                sessionID: session.id, profileID: session.profileID, driver: driver
            )
            do {
                let current = (connection as? any CurrentDatabaseAnnouncing)?.announcedDatabase ?? config.database
                if let database, database != current { try await connection.setDatabase(database) }
                for step in steps {
                    guard stop.reason == nil else { throw DriverError.cancelled }
                    try await Self.send(step, on: connection)
                }
            } catch {
                await connection.close()
                throw error
            }
            return connection
        }
        guard let opened = await boundedAnswer(within: patience, of: { await opening.result }) else {
            Task { if case .success(let connection) = await opening.result { await connection.close() } }
            throw MeasurementEnded.noConnection
        }
        return try opened.get()
    }
}
