import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import Foundation
import Testing

/// Answers each statement as scripted and records what it was asked. A
/// statement without an answer fails the way a server does that has no such
/// table.
private actor ScriptedActivity: ActivityQuerying {
    private var answers: [String: Result<ActivityRows, DriverError>] = [:]
    private(set) var asked: [String] = []

    func answer(_ statement: String?, columns: [String], _ rows: [[BerryValue]]) {
        guard let statement else { return }
        answers[statement] = .success(ActivityRows(columns: columns, rows: rows))
    }

    func fail(_ statement: String?, with error: DriverError) {
        guard let statement else { return }
        answers[statement] = .failure(error)
    }

    func rows(_ statement: String) async throws -> ActivityRows {
        asked.append(statement)
        guard let answer = answers[statement] else {
            throw DriverError.queryFailed(message: "no such table", code: 1146)
        }
        return try answer.get()
    }
}

/// What the provider makes of an engine's answers: the list for a login the
/// full one is refused to, and how far long statements are.
@Suite("Activity provider")
struct ActivityProviderTests {
    private static let listColumns = ["pid", "user", "db", "state", "phase", "query", "seconds"]

    private static func listed(_ pid: Int64, phase: String = "active", seconds: Int64 = 30) -> [BerryValue] {
        [.int(pid), .text("app"), .text("shop"), .text("executing"), .text(phase), .text("CREATE INDEX i ON t (c)"), .int(seconds)]
    }

    private static func snapshot(_ dialect: any SQLDialect, _ script: ScriptedActivity) async throws -> ActivitySnapshot {
        try await DialectActivityProvider(dialect: dialect).snapshot(ActivityContext(querying: script, ownSessions: [:]))
    }

    // MARK: The limited list

    /// MySQL refuses `INNODB_TRX` without PROCESS, SQL Server the views of
    /// transactions without VIEW SERVER STATE.
    @Test(arguments: [(DriverID.mysql, Int32(1227), "PROCESS"), (.sqlserver, 300, "VIEW SERVER STATE"), (.sqlserver, 297, "VIEW SERVER STATE")])
    func aRefusedListIsReadInItsLimitedFormAndNamesThePrivilege(driver: DriverID, code: Int32, privilege: String) async throws {
        let dialect: any SQLDialect = driver == .mysql ? MySQLDialect() : SQLServerDialect()
        let activity = try #require(dialect.activity)
        let limited = try #require(activity.limited)
        let script = ScriptedActivity()
        await script.answer(activity.access, columns: ["login", "user", "view_needs"], [[.text("low@%"), .text("low"), .null]])
        await script.fail(dialect.processListSQL(), with: .queryFailed(message: "Access denied", code: code))
        await script.answer(limited.sql, columns: Self.listColumns, [Self.listed(7, phase: "idle"), Self.listed(8, phase: "waiting")])

        let snapshot = try await Self.snapshot(dialect, script)

        #expect(snapshot.sessions.map(\.id.text) == ["7", "8"])
        #expect(snapshot.sessions.map(\.state) == [.idle, .waiting])
        #expect(snapshot.sessions.map(\.rawState) == ["executing", "executing"])
        #expect(snapshot.access == ActivityAccess(login: "low@%", user: "low", missingViewPrivilege: privilege))
        #expect(limited.privilege == privilege)
    }

    /// Another error of the full list still leaves the limited one to show,
    /// and blames no privilege for it.
    @Test func anotherErrorOfTheFullListNamesNoPrivilege() async throws {
        let dialect = MySQLDialect()
        let script = ScriptedActivity()
        await script.fail(dialect.processListSQL(), with: .queryFailed(message: "Unknown column", code: 1054))
        await script.answer(dialect.activity?.limited?.sql, columns: Self.listColumns, [Self.listed(7, phase: "idle")])

        let snapshot = try await Self.snapshot(dialect, script)

        #expect(snapshot.sessions.count == 1)
        #expect(snapshot.access.missingViewPrivilege == nil)
    }

    /// A lost connection or a statement the server stopped says nothing
    /// about privileges, and an engine without a limited list has only the
    /// error to show.
    @Test func whatIsNoRefusalIsAnError() async throws {
        var fields = ServerErrorFields()
        fields.isStop = true
        let failures: [(any SQLDialect, DriverError)] = [
            (MySQLDialect(), .connectionLost("reset by peer")),
            (MySQLDialect(), .queryFailed(message: "max_execution_time exceeded", code: 3024, fields: fields)),
            (PostgresDialect(), .queryFailed(message: "permission denied", code: nil)),
        ]
        for (dialect, failure) in failures {
            let script = ScriptedActivity()
            await script.fail(dialect.processListSQL(), with: failure)
            await script.answer(dialect.activity?.limited?.sql, columns: Self.listColumns, [Self.listed(7)])
            await #expect(throws: DriverError.self, "\(failure)") { _ = try await Self.snapshot(dialect, script) }
            #expect(await script.asked.last == dialect.processListSQL(), "\(failure)")
        }
    }

    // MARK: Progress

    /// PostgreSQL 13 has no `pg_stat_progress_copy`, so the statement that
    /// reads every progress view fails there and the shorter one answers.
    @Test func progressIsReadFromTheFirstStatementTheServerKnows() async throws {
        let dialect = PostgresDialect()
        let statements = try #require(dialect.activity?.progress)
        #expect(statements.count == 2)
        let script = ScriptedActivity()
        await script.answer(dialect.processListSQL(), columns: Self.listColumns, [Self.listed(41), Self.listed(42), Self.listed(43, seconds: 1)])
        await script.answer(
            statements[1], columns: ["pid", "progress", "step"],
            [[.int(41), .decimal("41.5"), .text("building index")], [.int(42), .null, .text("initializing")], [.int(99), .int(10), .null]]
        )

        let sessions = try await Self.snapshot(dialect, script).sessions

        #expect(sessions.map(\.progress) == [ActivityProgress(percent: 41.5, step: "building index"), nil, nil])
        #expect(sessions.first?.progress?.fraction == 0.415)
        #expect(Array(await script.asked.suffix(2)) == statements)
    }

    /// MariaDB answers the first statement, so MySQL's stage events are not
    /// asked for.
    @Test func theSecondStatementIsNotAskedOnceTheFirstAnswered() async throws {
        let dialect = MySQLDialect()
        let statements = try #require(dialect.activity?.progress)
        let script = ScriptedActivity()
        await script.answer(dialect.processListSQL(), columns: Self.listColumns, [Self.listed(7, phase: "unknown")])
        await script.answer(statements[0], columns: ["pid", "progress", "step"], [[.int(7), .double(250), .text("copy to tmp table")]])

        let sessions = try await Self.snapshot(dialect, script).sessions

        #expect(sessions.first?.progress == ActivityProgress(percent: 100, step: "copy to tmp table"))
        #expect(await script.asked.filter { statements.contains($0) } == [statements[0]])
    }

    /// A sleeping session's age is that of its last statement, and the
    /// app's own statements are short.
    @Test func progressIsAskedOnlyWhileAStatementRunsLong() async throws {
        let dialect = PostgresDialect()
        let statements = try #require(dialect.activity?.progress)
        for phase in ["idle", "idle in transaction"] {
            let script = ScriptedActivity()
            await script.answer(dialect.processListSQL(), columns: Self.listColumns, [Self.listed(7, phase: phase, seconds: 900), Self.listed(8, seconds: 4)])
            _ = try await Self.snapshot(dialect, script)
            #expect(await script.asked.filter { statements.contains($0) }.isEmpty, "\(phase)")
        }
    }

    @Test func progressIsAShareOfTheWhole() {
        #expect(ActivityProgress(percent: 40)?.fraction == 0.4)
        #expect(ActivityProgress(percent: 130)?.fraction == 1)
        for none in [nil, 0, -3, Double.nan, .infinity] { #expect(ActivityProgress(percent: none) == nil) }
    }
}
