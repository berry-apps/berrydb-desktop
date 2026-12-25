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
    public let takenAt: Date

    public init(raw: RawPlan, kind: Kind, takenAt: Date = Date()) {
        self.raw = raw
        self.kind = kind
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
        let work = Task { try await read(planOf: target, listedIn: listing, on: session, through: router) }
        let answer = await withTaskCancellationHandler {
            await boundedAnswer(within: planBound) { await work.result }
        } onCancel: {
            work.cancel()
        }
        guard let answer else {
            work.cancel()
            throw RunningPlanError.tookTooLong
        }
        return try answer.get()
    }

    private func read(
        planOf target: SessionSnapshot, listedIn listing: ServerActivityListing, on session: Session, through router: PlanRouter
    ) async throws -> RunningPlan {
        guard let source = session.dialect.activity?.plan else { throw RunningPlanError.noPlan }
        guard try await isStillRunning(target, after: listing, on: session) else { throw RunningPlanError.finished }
        do {
            let plan = switch source {
            case .inUse(let source): try await planInUse(by: target, from: source, on: session)
            case .estimate(let check): try await estimate(for: target, check: check, on: session, through: router)
            }
            guard try await isStillRunning(target, after: listing, on: session) else { throw RunningPlanError.finished }
            return plan
        } catch let error where !error.isCancellation && error as? RunningPlanError != .finished {
            // The servers say only that there is no plan for the session.
            let isStillRunning = try? await isStillRunning(target, after: listing, on: session)
            throw isStillRunning == false ? RunningPlanError.finished : error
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

    private func estimate(
        for target: SessionSnapshot, check: (String) -> String?, on session: Session, through router: PlanRouter
    ) async throws -> RunningPlan {
        guard let sql = check(target.key.id.text) else { throw RunningPlanError.noPlan }
        let querying = MonitorQuerying(session: session, connection: try await connections.connection(for: session))
        guard let answer = try await querying.rows(sql).records.first else { throw RunningPlanError.finished }
        guard answer.number("is_whole") == 1 else { throw RunningPlanError.cutOff }
        let lacksValues = PlanReader.parameter(in: target.query) != nil
        guard !lacksValues || answer.number("plans_placeholders") == 1 else { throw RunningPlanError.lacksValues }
        guard !target.database.isEmpty else { throw RunningPlanError.otherDatabase(target.database) }
        let steps = try QueryService.planSteps(for: target.query, detail: .structured, lacksValues: lacksValues, on: session)
        do {
            let raw = try await router.capture(steps, inDatabase: target.database, on: session)
            return RunningPlan(raw: raw, kind: .estimate(withoutValues: lacksValues))
        } catch SidePlanRefused.noConnection {
            throw RunningPlanError.otherDatabase(target.database)
        }
    }
}
