import BerryDriverKit
import Foundation

/// The plan of a statement that another session runs.
public struct RunningPlan: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// The plan the statement is carried out with.
        case inUse
        /// Made for the same text by another connection. With
        /// `withoutValues` the statement has placeholders whose values the
        /// server does not tell.
        case estimate(withoutValues: Bool)
    }

    public let raw: RawPlan
    public let kind: Kind
    /// The schemas an estimate looked for tables in that are named without
    /// one. Those of the session can be others.
    public let searchPath: String?
    public let takenAt: Date

    public init(raw: RawPlan, kind: Kind, searchPath: String? = nil, takenAt: Date = Date()) {
        self.raw = raw
        self.kind = kind
        self.searchPath = searchPath
        self.takenAt = takenAt
    }
}

public enum RunningPlanError: Error, Equatable, Sendable {
    /// The session ended or runs something else.
    case finished
    /// The server lists only the beginning of the statement.
    case cutOff
    /// The server has no plan for what the session runs.
    case noPlan
    /// The statement has placeholders and the server is too old to plan it
    /// without their values.
    case lacksValues
    /// The server is too old to give the plan of another session.
    case tooOld
    /// The server found no table or function of that name in `searchPath`.
    case unknownName(String, searchPath: String)
    case missingPrivilege(String)
    /// BerryDB has no connection to the database the session works in.
    case otherDatabase(String)
    case tookTooLong
}

extension ServerActivityMonitor {
    /// How the statements begin that the servers plan and that a session can
    /// run by themselves.
    private static let plannedLeads: Set<String> = [
        "SELECT", "WITH", "VALUES", "TABLE", "INSERT", "REPLACE", "UPDATE", "DELETE", "MERGE",
    ]
    /// How far into a text is looked for its beginning.
    private static let leadLimit = 4_096

    /// Whether what `session` runs can have a plan, as far as its text
    /// tells.
    ///
    /// An estimate is made for the text, so all of it has to be one
    /// statement: the server does not tell which of several runs. For a plan
    /// in use the beginning is enough. SQL Server lists the whole batch, or
    /// the text that made the procedure, so there only a lone schema change
    /// or the like is known to have none.
    public static func mayHavePlan(_ session: SessionSnapshot, from source: RunningPlanSource, driver: DriverID) -> Bool {
        guard session.runsStatement else { return false }
        var text = session.query
        if case .inUse = source, text.utf8.count > leadLimit { text = String(decoding: text.utf8.prefix(leadLimit), as: UTF8.self) }
        let statements = SQLLexer.lex(text, driver: driver).statements.filter { statement in
            statement.tokens.contains { $0.kind != .punctuation(";") }
        }
        guard let first = statements.first else { return false }
        let words = first.tokens.filter { $0.kind != .punctuation("(") }.prefix(4).map { token in
            token.kind == .word ? token.text(in: text).uppercased() : ""
        }
        guard let lead = words.first else { return false }
        if driver == .sqlserver {
            let isAlone = statements.count == 1 && first.transactSQLBoundaries.isEmpty
            guard isAlone, unplannedLeads.contains(lead) else { return true }
            return !words.allSatisfy { !routines.contains($0) }
        }
        if case .estimate = source, statements.count > 1 { return false }
        return plannedLeads.contains(lead)
    }

    private static let unplannedLeads: Set<String> = [
        "ALTER", "BACKUP", "CREATE", "DBCC", "DENY", "DROP", "GRANT", "RESTORE", "REVOKE", "TRUNCATE", "WAITFOR",
    ]
    private static let routines: Set<String> = ["PROC", "PROCEDURE", "FUNCTION", "TRIGGER"]

    /// The plan of the statement `target` runs, which `listing` showed. The
    /// statement itself is neither touched nor run again.
    ///
    /// The session is looked at before and after: a server asked for the
    /// plan of a session gives that of whatever it runs by then. Everything
    /// goes over the monitor connection and, for an estimate, the read-only
    /// connection of `router` to the session's database, so nothing waits
    /// for the user's own statements. Throws `RunningPlanError`, or the
    /// server's error.
    public func plan(
        of target: SessionSnapshot, listedIn listing: ServerActivityListing, on session: Session, through router: PlanRouter
    ) async throws -> RunningPlan {
        guard let plan = try await boundedResult(within: planBound, of: {
            try await read(planOf: target, listedIn: listing, on: session, through: router)
        }) else { throw RunningPlanError.tookTooLong }
        return plan
    }

    private func read(
        planOf target: SessionSnapshot, listedIn listing: ServerActivityListing, on session: Session, through router: PlanRouter
    ) async throws -> RunningPlan {
        guard let source = session.dialect.activity?.plan else { throw RunningPlanError.noPlan }
        guard try await isStillRunning(target, after: listing, on: session) else { throw RunningPlanError.finished }
        do {
            let plan = switch source {
            case .inUse(let source): try await planInUse(by: target, from: source, on: session)
            case .estimate(let check, let searchPath):
                try await estimate(for: target, check: check, searchPath: searchPath, on: session, through: router)
            }
            guard try await isStillRunning(target, after: listing, on: session) else { throw RunningPlanError.finished }
            return plan
        } catch let error where !error.isCancellation && error as? RunningPlanError != .finished {
            // The servers say only that there is no plan for the session.
            let goesOn = try? await isStillRunning(target, after: listing, on: session)
            throw goesOn == false ? RunningPlanError.finished : error
        }
    }

    private func isStillRunning(
        _ target: SessionSnapshot, after listing: ServerActivityListing, on session: Session
    ) async throws -> Bool {
        let current = try await self.listing(for: session, following: listing, withLockWaits: false)
        guard let now = current.sessions.first(where: { $0.key.id == target.key.id }) else { return false }
        return target.describesSameActivity(as: now) && now.runsStatement
    }

    private func planInUse(
        by target: SessionSnapshot, from source: RunningPlanSource.InUse, on session: Session
    ) async throws -> RunningPlan {
        guard let sql = source.sql(target.key.id.text) else { throw RunningPlanError.noPlan }
        let connection = try await connections.connection(for: session)
        let raw: RawPlan
        do {
            raw = try await QueryService.capturePlan(
                PlanSteps(plan: sql, format: source.format), on: session, via: { connection.execute($0) }, isBackground: true
            )
        } catch DriverError.queryFailed(_, let code?, _) where source.refusals.contains(code) {
            throw RunningPlanError.missingPrivilege(source.privilege)
        } catch DriverError.queryFailed(_, let code?, _) where Self.withoutPlan.contains(code) {
            throw RunningPlanError.noPlan
        } catch DriverError.queryFailed(_, let code?, _) where code == Self.syntaxError && source.format == .mysqlJSON {
            throw RunningPlanError.tooOld
        }
        let answer = raw.rows.first?.first ?? .null
        guard answer != .null, !MySQLPlanReader.holdsNoPlan(raw) else { throw RunningPlanError.noPlan }
        return RunningPlan(raw: raw, kind: .inUse)
    }

    /// MySQL's "EXPLAIN FOR CONNECTION command is supported only for
    /// SELECT/UPDATE/INSERT/DELETE/REPLACE"
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html#error_er_explain_not_supported),
    /// its "Unknown thread id", and MariaDB's "Target is not executing an
    /// operation with a query plan"
    /// (https://mariadb.com/kb/en/mariadb-error-code-reference/).
    private static let withoutPlan: Set<Int32> = [3012, 1094, 1933]
    /// What a MySQL or MariaDB server answers that does not know
    /// `EXPLAIN … FOR CONNECTION`, which came with MySQL 5.7 and MariaDB 10.9
    /// (https://dev.mysql.com/doc/refman/5.7/en/explain-for-connection.html,
    /// https://mariadb.com/kb/en/explain/).
    private static let syntaxError: Int32 = 1064
    /// PostgreSQL's `undefined_table` and `undefined_function`
    /// (https://www.postgresql.org/docs/current/errcodes-appendix.html).
    private static let unknownNames: Set = ["42P01", "42883"]

    /// The server's words when it did not find a table or function.
    static func unknownName(in error: any Error) -> String? {
        guard case DriverError.queryFailed(let message, _, let fields?) = error, let code = fields.code,
              unknownNames.contains(code) else { return nil }
        return message
    }

    private func estimate(
        for target: SessionSnapshot, check: (String) -> String?, searchPath: String, on session: Session, through router: PlanRouter
    ) async throws -> RunningPlan {
        guard let sql = check(target.key.id.text) else { throw RunningPlanError.noPlan }
        let querying = MonitorQuerying(session: session, connection: try await connections.connection(for: session))
        guard let answer = try await querying.rows(sql).records.first else { throw RunningPlanError.finished }
        guard answer.number("is_whole") == 1 else { throw RunningPlanError.cutOff }
        let lacksValues = PlanReader.parameter(in: target.query) != nil
        guard !lacksValues || answer.number("plans_placeholders") == 1 else { throw RunningPlanError.lacksValues }
        guard !target.database.isEmpty else { throw RunningPlanError.otherDatabase(target.database) }
        let steps = try QueryService.planSteps(for: target.query, detail: .structured, lacksValues: lacksValues, on: session)
        func lookedUpIn() async -> String? {
            await router.text(from: searchPath, inDatabase: target.database, on: session).flatMap { $0.isEmpty ? nil : $0 }
        }
        do {
            let raw = try await router.capture(steps, inDatabase: target.database, on: session)
            return RunningPlan(raw: raw, kind: .estimate(withoutValues: lacksValues), searchPath: await lookedUpIn())
        } catch SidePlanRefused.noConnection {
            throw RunningPlanError.otherDatabase(target.database)
        } catch {
            guard let message = Self.unknownName(in: error), let path = await lookedUpIn() else { throw error }
            throw RunningPlanError.unknownName(message, searchPath: path)
        }
    }
}
