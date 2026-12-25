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
    /// The one text that is approved and sent.
    let text: String
    let format: PlanFormat
    /// Switches the connection to answering with what it measured.
    let setup: [String]

    public struct Unseen: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let openTransaction = Unseen(rawValue: 1)
        /// Temporary tables and settings.
        public static let sessionState = Unseen(rawValue: 2)
    }

    public static let defaultLimit: Duration = .seconds(60)
    /// How long opening the connection may take, and how long a statement that
    /// was told to end, or the rollback, may leave the server without a word.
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
    /// It calls something whose effect no rollback takes back.
    case actsOutside
    /// MySQL measures no INSERT.
    case insertOnMySQL
    /// MySQL measures an UPDATE or DELETE only when it names several tables.
    case oneTableOnMySQL
    case needsNewerServer(version: String)
    /// Its engine has no transactions, so a change of it would stay.
    case tableWithoutTransactions(String)
    /// Which tables are behind it is not looked up.
    case view(String)
}

/// How a run ended that has no plan to show, when it was not the statement
/// that failed.
public enum MeasurementEnded: Error, Sendable, Equatable {
    /// The user stopped it. It was rolled back, or never sent.
    case stopped
    case timeLimit(Duration)
    /// No connection was to be had in time, so nothing was sent.
    case noConnection
    /// The connection was lost, or the server no longer answered, so what
    /// became of the statement is not known.
    case lost
    /// The statement ended, but the server did not confirm the rollback.
    case notRolledBack(String)
}

/// What a run is ended with, by the user or by its time limit.
public final class MeasurementStop: Sendable {
    fileprivate enum Reason { case user, timeLimit, isOver }

    fileprivate let run = StatementRun()
    private let asked = FirstAnswer<Reason>()
    private let taken = Mutex<Reason?>(nil)

    public init() {}

    /// Ends the statement on the server. The run then ends once it was rolled
    /// back.
    public func stop() { ask(.user) }

    fileprivate func ask(_ reason: Reason) {
        let isFirst = taken.withLock { current in
            guard current == nil else { return false }
            current = reason
            return true
        }
        guard isFirst else { return }
        if reason != .isOver { _ = run.stop() }
        asked.give(reason)
    }

    fileprivate var reason: Reason? { taken.withLock { $0 } }

    /// Returns `patience` after the statement was told to end, or once the
    /// run is over.
    fileprivate func wait(limit: Duration, patience: Duration) async {
        if await boundedAnswer(within: limit, of: { await self.asked.value() }) == nil { ask(.timeLimit) }
        guard reason != .isOver else { return }
        try? await Task.sleep(for: patience)
    }
}

// MARK: - Before the run

extension StatementMeasurement {
    /// Looks at `statement` and at the tables it names. Throws
    /// `MeasurementRefused` for one that cannot be measured, or not undone.
    public static func prepare(_ statement: String, on session: Session) async throws -> StatementMeasurement {
        let driver = session.config.driver
        let isWrite = try check(statement, driver: driver)
        var unseen: Unseen = []
        let tracker = SessionStateTracker.shared
        let state = tracker.state(for: session.id)
        if state.hasOpenTransaction || state.isAutocommitOff { unseen.insert(.openTransaction) }
        let holdsState = driver == .postgres
            ? state.hasSessionLocalState : tracker.holdsMoreThanItsDatabase(sessionID: session.id)
        if holdsState || tracker.hasChangedSettings(sessionID: session.id) { unseen.insert(.sessionState) }

        func measurement(_ text: String, _ format: PlanFormat, setup: [String] = []) -> StatementMeasurement {
            StatementMeasurement(
                statement: statement, isWrite: isWrite, unseen: unseen, text: text, format: format, setup: setup
            )
        }
        switch driver {
        case .postgres:
            let request = PlanRequest(statement: statement, kind: .actual, detail: .structured)
            return measurement(try session.dialect.planSteps(for: request).plan, .postgresJSON)
        case .sqlserver:
            // The server answers with the rows of the statement and then with
            // its plan
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-statistics-xml-transact-sql).
            return measurement(statement, .sqlServerShowplanXML, setup: ["SET STATISTICS XML ON"])
        case .mysql:
            let version = try await value(of: "SELECT VERSION()", on: session)
            let isMariaDB = version.contains("MariaDB")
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

    /// Whether `statement` is anything but a proven read. Told from its text
    /// alone, so what a function of the database does is not known.
    static func check(_ statement: String, driver: DriverID) throws -> Bool {
        guard isAvailable(on: driver) else { throw MeasurementRefused.onlyEstimates }
        guard !PlanReader.isExplain(statement, driver: driver) else { throw MeasurementRefused.asksForPlan }
        for reading in SQLLexer.readings(statement, driver: driver).readings {
            let statements = reading.statements.filter { $0.tokens.contains { $0.kind != .punctuation(";") } }
            var steps = 0
            guard statements.count == 1, !SQLStatementClassifier.isAmbiguous(reading, driver: driver, steps: &steps) else {
                throw MeasurementRefused.notOneStatement
            }
        }
        let leads: Set = ["SELECT", "INSERT", "UPDATE", "DELETE", "MERGE"]
        guard let query = SingleQuery(statement, driver: driver, leads: leads) else {
            throw MeasurementRefused.otherStatement
        }
        if driver == .sqlserver, query.mayLeadOn { throw MeasurementRefused.notOneStatement }
        // `SELECT … INTO` makes a table or a file.
        let changesRows = query.words.contains { ["INSERT", "MERGE"].contains($0) }
        guard changesRows || !query.words.contains("INTO") else { throw MeasurementRefused.otherStatement }
        guard !SQLReadProof.mayActOutside(statement, besidesNextValue: true) else { throw MeasurementRefused.actsOutside }
        for operation in DangerGuard.classify(statement, driver: driver) {
            switch operation.effect {
            // A call with an effect of its own is let through above.
            case .read, .lockingRead, .dataWrite, .serverSideEffect: continue
            default: throw MeasurementRefused.otherStatement
            }
        }
        return !SQLReadProof.isPortablyReadOnly(statement, driver: driver)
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

    /// Refuses a write that names a table whose engine has no transactions, or
    /// a view. Every name in the text is looked up, so a table that is only
    /// read counts as well. A table that a trigger writes to is not found.
    private static func checkTables(of statement: String, on session: Session) async throws {
        let tokens = SQLLexer.lex(statement, driver: .mysql).statements.flatMap(\.tokens)
        let names = Set(tokens.compactMap { token -> String? in
            switch token.kind {
            case .word: token.text(in: statement)
            case .quotedIdentifier: SQLStatementClassifier.unquoted(token.text(in: statement))
            default: nil
            }
        })
        let list = names.sorted().map(session.dialect.stringLiteral).joined(separator: ", ")
        guard !list.isEmpty else { return }
        let query = """
            SELECT CONCAT(t.TABLE_TYPE = 'VIEW', t.TABLE_NAME) FROM information_schema.TABLES t \
            LEFT JOIN information_schema.ENGINES e ON e.ENGINE = t.ENGINE \
            WHERE (t.TABLE_SCHEMA = DATABASE() OR t.TABLE_SCHEMA IN (\(list))) AND t.TABLE_NAME IN (\(list)) \
            AND (t.TABLE_TYPE = 'VIEW' OR COALESCE(e.TRANSACTIONS, 'NO') <> 'YES') ORDER BY 1 LIMIT 1
            """
        let found = try await value(of: query, on: session)
        guard let kind = found.first else { return }
        let name = String(found.dropFirst())
        throw kind == "1" ? MeasurementRefused.view(name) : .tableWithoutTransactions(name)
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

    /// Runs the statement for at most `limit` and rolls it back. Returns what
    /// the server measured. Throws `MeasurementEnded`, or the error of the
    /// server when the statement itself failed. A test passes `patience` and
    /// `driverType` for a scripted driver.
    package func run(
        on session: Session, limit: Duration = StatementMeasurement.defaultLimit,
        patience: Duration = StatementMeasurement.patience, authorization: WriteAuthorization,
        stop: MeasurementStop = MeasurementStop(),
        driverType: @escaping @Sendable (DriverID) -> (any DatabaseDriver.Type)? = DriverRegistry.driverType
    ) async throws -> RawPlan {
        defer { authorization.finish() }
        defer { stop.ask(.isOver) }
        let connection = try await Self.open(for: session, within: Self.patience, driverType: driverType)
        do {
            for text in setup + [begin(for: session)] { try await Self.send(text, on: connection) }
        } catch {
            await connection.close()
            throw error
        }
        let running = Task { await capture(on: session, connection, authorization: authorization, stop: stop) }
        // Whichever is first: the end of the statement, or `patience` after
        // it was told to end.
        let first = FirstAnswer<Result<RawPlan, any Error>>()
        Task { first.give(await running.value) }
        Task {
            await stop.wait(limit: limit, patience: patience)
            first.give(.failure(MeasurementEnded.lost))
        }
        let result = await first.value()
        let refusal = Self.isLost(result) ? nil : await Self.rollBack(session, connection, within: patience)
        // Not waited for, since a server that stopped answering would hold up
        // the answer to the user. A MySQL connection that closes under a
        // statement can stop the process (`MySQLDriverConnection.close()`).
        Task {
            _ = await running.value
            await connection.close()
        }
        return try conclude(result, rollback: refusal, stop: stop, limit: limit)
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
                via: { connection.execute($0) }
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
        if let ended = error as? MeasurementEnded { return ended == .lost }
        return error.isLostConnection
    }

    /// Nil once the server has confirmed it, and what it said otherwise.
    private static func rollBack(
        _ session: Session, _ connection: any DriverConnection, within patience: Duration
    ) async -> String? {
        let rollback = session.dialect.transactions.rollback ?? "ROLLBACK"
        let answer = await boundedAnswer(within: patience) { () -> String in
            do {
                try await send(rollback, on: connection)
                return ""
            } catch {
                return QueryFailure(error).message
            }
        }
        guard let answer else { return "" }
        return answer.isEmpty ? nil : answer
    }

    private func conclude(
        _ result: Result<RawPlan, any Error>, rollback failure: String?, stop: MeasurementStop, limit: Duration
    ) throws -> RawPlan {
        if Self.isLost(result) { throw MeasurementEnded.lost }
        // A read has nothing to take back.
        if isWrite, let failure { throw MeasurementEnded.notRolledBack(failure) }
        switch result {
        case .success(let plan): return plan
        case .failure(let error):
            guard error.isCancellation else { throw error }
            switch stop.reason {
            case .user: throw MeasurementEnded.stopped
            case .timeLimit: throw MeasurementEnded.timeLimit(limit)
            // Somebody else ended it on the server.
            case .isOver, nil: throw error
            }
        }
    }

    private static func send(_ text: String, on connection: any DriverConnection) async throws {
        for try await _ in connection.execute(text) {}
    }

    /// A new connection in the database the session is in.
    private static func open(
        for session: Session, within patience: Duration,
        driverType: @escaping @Sendable (DriverID) -> (any DatabaseDriver.Type)?
    ) async throws -> any DriverConnection {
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
