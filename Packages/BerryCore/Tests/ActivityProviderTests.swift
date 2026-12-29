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
        await script.answer(activity.access, columns: ["login", "view_needs"], [[.text("low@%"), .null]])
        await script.fail(dialect.processListSQL(), with: .queryFailed(message: "Access denied", code: code))
        await script.answer(limited.sql, columns: Self.listColumns, [Self.listed(7, phase: "idle"), Self.listed(8, phase: "waiting")])

        let snapshot = try await Self.snapshot(dialect, script)

        #expect(snapshot.sessions.map(\.id.text) == ["7", "8"])
        #expect(snapshot.sessions.map(\.state) == [.idle, .waiting])
        #expect(snapshot.sessions.map(\.rawState) == ["executing", "executing"])
        #expect(snapshot.access == ActivityAccess(
            login: "low@%", missingViewPrivilege: privilege, leavesOutSessions: true, source: activity.listName
        ))
        #expect(limited.privilege == privilege)
    }

    /// Another error of the full list still leaves the limited one to show.
    /// It blames no privilege and says what the server answered, since the
    /// list on show knows of no transaction and of no wait for a row.
    @Test func anotherErrorOfTheFullListNamesNoPrivilege() async throws {
        let dialect = MySQLDialect()
        let script = ScriptedActivity()
        await script.fail(dialect.processListSQL(), with: .queryFailed(message: "Unknown column", code: 1054))
        await script.answer(dialect.activity?.limited?.sql, columns: Self.listColumns, [Self.listed(7, phase: "idle")])

        let snapshot = try await Self.snapshot(dialect, script)

        #expect(snapshot.sessions.count == 1)
        #expect(snapshot.access.missingViewPrivilege == nil)
        #expect(snapshot.access.listFailure == "Unknown column")
        #expect(snapshot.access.isLimited)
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

    // MARK: The newer list

    private static func answerAccess(_ script: ScriptedActivity, version: String, isSetUp: Bool = true) async {
        await script.answer(
            MySQLDialect().activity?.access, columns: ["login", "view_needs", "version", "has_current"],
            [[.text("app@%"), .null, .text(version), .int(isSetUp ? 1 : 0)]]
        )
    }

    /// The releases before leave sessions out of the newer table, see
    /// `MySQLVersion.listsEverySession`.
    @Test(arguments: [
        ("8.4.13", true, true), ("8.4.13-log", true, true), ("8.4.13-13.1", true, true), ("9.2.0", true, true), ("9.7.4", true, true),
        ("26.10.0", true, true), ("8.4.12", true, false), ("8.4.0", true, false), ("8.0.46", true, false), ("8.0.22", true, false),
        ("9.0.1", true, false), ("9.1.2", true, false), ("5.7.44-log", true, false), ("11.8.10-MariaDB-ubu2404", true, false),
        ("5.5.5-10.11.6-MariaDB", true, false), ("11.8.10-mariadb", true, false), ("unknown", true, false), ("", true, false),
        // The performance schema is off or too small.
        ("8.4.13", false, false),
    ])
    func theNewerListIsReadWhereItHasEverySession(version: String, isSetUp: Bool, isNewer: Bool) async throws {
        let dialect = MySQLDialect()
        let activity = try #require(dialect.activity), current = try #require(activity.current)
        let older = try #require(dialect.processListSQL())
        let script = ScriptedActivity()
        await Self.answerAccess(script, version: version, isSetUp: isSetUp)
        for list in [current.sql, older] {
            await script.answer(list, columns: Self.listColumns, [Self.listed(7, phase: "idle")])
        }

        let snapshot = try await Self.snapshot(dialect, script)

        #expect(snapshot.sessions.map(\.id.text) == ["7"])
        #expect(snapshot.access.source == (isNewer ? "performance_schema.processlist" : "information_schema.PROCESSLIST"))
        #expect(await script.asked == [activity.access, isNewer ? current.sql : older])
    }

    /// A server that does not know one of the settings refuses the question
    /// that has them. The statement that gives a privilege needs the login.
    @Test func theLoginIsKnownWhereASettingIsNot() async throws {
        let dialect = MySQLDialect()
        let activity = try #require(dialect.activity), login = try #require(activity.login)
        let older = try #require(dialect.processListSQL())
        let script = ScriptedActivity()
        await script.fail(activity.access, with: .queryFailed(message: "Unknown system variable", code: 1193))
        await script.answer(login, columns: ["login"], [[.text("app@%")]])
        await script.answer(older, columns: Self.listColumns, [Self.listed(7, phase: "idle")])

        let snapshot = try await Self.snapshot(dialect, script)

        #expect(snapshot.access == ActivityAccess(login: "app@%", source: activity.listName))
        #expect(await script.asked == [activity.access, login, older])
    }

    /// A refresh asks for the list alone, whichever it is.
    @Test(arguments: ["8.4.13", "8.0.46"])
    func aRefreshReadsTheSameListAndAsksNothingElse(version: String) async throws {
        let dialect = MySQLDialect()
        let script = ScriptedActivity()
        await Self.answerAccess(script, version: version)
        for list in [dialect.activity?.current?.sql, dialect.processListSQL()] {
            await script.answer(list, columns: Self.listColumns, [Self.listed(7, phase: "idle")])
        }
        let first = try await Self.snapshot(dialect, script)
        let next = try await DialectActivityProvider(dialect: dialect).snapshot(
            ActivityContext(querying: script, ownSessions: [:], knownAccess: first.access)
        )
        let asked = await script.asked
        #expect(asked.count == 3 && asked[1] == asked[2] && next.access == first.access)
    }

    /// Whatever keeps the newer table from answering, the older one has the
    /// list it had before, and nothing says that something is missing.
    @Test(arguments: [Int32(1142), 1146, 1054])
    func whereTheNewerListFailsTheOlderOneIsReadFromThenOn(code: Int32) async throws {
        let dialect = MySQLDialect()
        let activity = try #require(dialect.activity), current = try #require(activity.current)
        let list = try #require(dialect.processListSQL())
        let script = ScriptedActivity()
        await Self.answerAccess(script, version: "8.4.13")
        await script.fail(current.sql, with: .queryFailed(message: "refused", code: code))
        // An answer that is not the whole list is no reason to stay with it.
        await script.answer(current.limited.sql, columns: Self.listColumns, [Self.listed(7, phase: "idle")])
        await script.answer(list, columns: Self.listColumns, [Self.listed(7, phase: "idle"), Self.listed(8, phase: "idle")])

        let first = try await Self.snapshot(dialect, script)
        #expect(first.sessions.map(\.id.text) == ["7", "8"])
        #expect(first.access == ActivityAccess(login: "app@%", source: activity.listName))

        let before = await script.asked.count
        _ = try await DialectActivityProvider(dialect: dialect).snapshot(
            ActivityContext(querying: script, ownSessions: [:], knownAccess: first.access)
        )
        #expect(Array(await script.asked.dropFirst(before)) == [list])
    }

    /// The table of transactions is refused without PROCESS, not the list. The
    /// next read asks only for what the login may read.
    @Test func withoutThePrivilegeTheNewerListIsReadInItsLimitedForm() async throws {
        let dialect = MySQLDialect()
        let current = try #require(dialect.activity?.current)
        let script = ScriptedActivity()
        await Self.answerAccess(script, version: "8.4.13")
        await script.fail(current.sql, with: .queryFailed(message: "Access denied", code: 1227))
        await script.answer(current.limited.sql, columns: Self.listColumns, [Self.listed(7, phase: "idle")])

        let first = try await Self.snapshot(dialect, script)
        #expect(first.sessions.count == 1)
        #expect(first.access == ActivityAccess(
            login: "app@%", missingViewPrivilege: "PROCESS", leavesOutSessions: true, source: current.name
        ))
        _ = try await DialectActivityProvider(dialect: dialect).snapshot(
            ActivityContext(querying: script, ownSessions: [:], knownAccess: first.access)
        )
        #expect(Array(await script.asked.suffix(2)) == [current.limited.sql, current.limited.sql])
    }

    /// The older list would only take as long again.
    @Test func aNewerListThatTheServerStoppedIsAnError() async throws {
        let dialect = MySQLDialect()
        let current = try #require(dialect.activity?.current)
        var fields = ServerErrorFields()
        fields.isStop = true
        for failure in [DriverError.connectionLost("reset"), .queryFailed(message: "stopped", code: 3024, fields: fields)] {
            let script = ScriptedActivity()
            await Self.answerAccess(script, version: "8.4.13")
            await script.fail(current.sql, with: failure)
            await script.answer(dialect.processListSQL(), columns: Self.listColumns, [Self.listed(7)])
            await #expect(throws: DriverError.self, "\(failure)") { _ = try await Self.snapshot(dialect, script) }
            #expect(await script.asked.last == current.sql, "\(failure)")
        }
    }

    /// Neither statement reads the other's table: the older one takes a mutex
    /// of the whole server.
    @Test func eachListReadsItsOwnTable() throws {
        let dialect = MySQLDialect()
        let activity = try #require(dialect.activity), current = try #require(activity.current)
        for list in [current.sql, current.limited.sql] {
            #expect(!list.contains("information_schema.PROCESSLIST") && list.contains(current.name))
        }
        for list in [try #require(dialect.processListSQL()), try #require(activity.limited?.sql)] {
            #expect(!list.contains(current.name) && list.contains("information_schema.PROCESSLIST"))
        }
    }

    // MARK: Ages

    @Test(arguments: [BerryValue.text("nan"), .double(.infinity), .decimal("1e300")])
    func anAgeThatIsNoTimeIsLeftOut(age: BerryValue) async throws {
        let dialect = PostgresDialect()
        let script = ScriptedActivity()
        await script.answer(dialect.processListSQL(), columns: ["pid", "phase", "seconds", "transaction_seconds"], [[.int(41), .text("active"), age, age]])
        let waits = try #require(dialect.activity?.lockWaits.first?.statements.first)
        await script.answer(waits, columns: ["waiter", "blocker", "lock", "wait_seconds"], [[.int(41), .int(42), .text("x"), age]])

        let session = try #require(try await Self.snapshot(dialect, script).sessions.first)
        #expect(session.key.id.text == "41" && session.statementAge == nil && session.transactionAge == nil)
        let wait = try #require(await DialectActivityProvider(dialect: dialect).lockWaits(script).waits.first)
        #expect(wait.waiter.text == "41" && wait.age == nil)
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

    // MARK: Who waits for whom

    private static let waitColumns = ["waiter", "blocker", "kind", "blocker_name", "object", "lock", "wait_seconds", "queued"]

    private static func waitRow(
        _ waiter: Int64, _ blocker: Int64?, kind: String = "session", name: String? = nil, object: String? = "public.orders",
        lock: String = "row", seconds: Double? = 4, queued: Bool = false
    ) -> [BerryValue] {
        let blockedBy: BerryValue = blocker.map(BerryValue.int) ?? .null
        let named: BerryValue = name.map(BerryValue.text) ?? .null
        let locked: BerryValue = object.map(BerryValue.text) ?? .null
        let waited: BerryValue = seconds.map(BerryValue.double) ?? .null
        return [.int(waiter), blockedBy, .text(kind), named, locked, .text(lock), waited, .int(queued ? 1 : 0)]
    }

    /// PostgreSQL 13 has no `waitstart`, so the first statement fails there
    /// and the second answers.
    @Test func whoWaitsForWhomIsReadFromTheFirstStatementTheServerKnows() async throws {
        let dialect = PostgresDialect()
        let statements = try #require(dialect.activity?.lockWaits.first?.statements)
        #expect(statements.count == 2)
        let script = ScriptedActivity()
        await script.answer(statements[1], columns: Self.waitColumns, [
            Self.waitRow(8, 7),
            Self.waitRow(9, 8, lock: "table", seconds: nil, queued: true),
            Self.waitRow(10, nil, kind: "prepared", name: "nightly", object: nil),
            // A session is not its own blocker.
            Self.waitRow(11, 11),
        ])

        let waits = await DialectActivityProvider(dialect: dialect).lockWaits(script)

        let (seven, eight) = (ServerSessionID(7), ServerSessionID(8))
        #expect(waits == LockWaits([
            LockWait(waiter: eight, blocker: .session(seven), object: "public.orders", lock: "row", age: .seconds(4)),
            LockWait(waiter: ServerSessionID(9), blocker: .session(eight), object: "public.orders", lock: "table", isQueued: true),
            LockWait(waiter: ServerSessionID(10), blocker: .prepared("nightly"), lock: "row", age: .seconds(4)),
        ]))
        #expect(await script.asked == statements)
    }

    /// MySQL keeps the waits for rows and those for tables in two places,
    /// and both are read. A login that may not read one is told the
    /// privilege, and a server that does not record the locks on tables says
    /// so in a row of its own.
    @Test func eachSourceIsReadAndARefusalNamesThePrivilege() async throws {
        let dialect = MySQLDialect()
        let activity = try #require(dialect.activity)
        let sources = activity.lockWaits
        #expect(sources.map(\.statements.count) == [2, 1])
        let script = ScriptedActivity()
        for statement in sources[0].statements {
            await script.fail(statement, with: .queryFailed(message: "SELECT command denied", code: 1142))
        }
        await script.answer(sources[1].statements[0], columns: Self.waitColumns, [
            Self.waitRow(80, 76, object: "shop.orders", lock: "table", seconds: nil),
            [.null, .null, .text("uncovered"), .text("instrument"), .null, .null, .null, .int(0)],
        ])

        let waits = await DialectActivityProvider(dialect: dialect).lockWaits(script)

        #expect(waits.waits.map(\.waiter.text) == ["80"])
        #expect(waits.missingPrivilege == "SELECT ON performance_schema.*")
        #expect(waits.omitsTableLocks && waits.isRead && waits.tableLockSwitch == .instrument)
        #expect(await script.asked == sources.flatMap(\.statements))
        // The privilege names its own tables, so the statement adds none.
        #expect(activity.grant("SELECT ON performance_schema.*", "app@10.0.0.%") == "GRANT SELECT ON performance_schema.* TO `app`@`10.0.0.%`;")
        #expect(activity.grant("PROCESS", "app@%") == "GRANT PROCESS ON *.* TO `app`@`%`;")
    }

    /// MariaDB has no `data_lock_waits`, and its own tables of lock waits
    /// need no privilege on the performance schema.
    @Test func aStatementThatAnswersLeavesNoPrivilegeMissing() async throws {
        let dialect = MySQLDialect()
        let rows = try #require(dialect.activity?.lockWaits.first)
        let script = ScriptedActivity()
        await script.fail(rows.statements[0], with: .queryFailed(message: "SELECT command denied", code: 1142))
        await script.answer(rows.statements[1], columns: Self.waitColumns, [Self.waitRow(8, 7, object: "shop.orders")])

        let waits = await DialectActivityProvider(dialect: dialect).lockWaits(script)

        #expect(waits.waits.count == 1)
        #expect(waits.missingPrivilege == nil && waits.isRead)
    }

    /// MariaDB comes with its performance schema off, see
    /// `MySQLDialect.activity`. Where it refuses the table to a login all
    /// the same, no privilege would get that login an answer, so none is
    /// named.
    @Test(arguments: [true, false])
    func aRefusalOfWhatTheServerDoesNotRecordBlamesNoPrivilege(isOff: Bool) async throws {
        let dialect = MySQLDialect()
        let sources = try #require(dialect.activity?.lockWaits)
        let tables = try #require(sources.last)
        let script = ScriptedActivity()
        await script.answer(sources[0].statements[0], columns: Self.waitColumns, [])
        await script.fail(tables.statements[0], with: .queryFailed(message: "SELECT command denied", code: 1142))
        await script.answer(tables.unrecorded, columns: ["blocker_name"], isOff ? [[.text("performance_schema")]] : [])

        let waits = await DialectActivityProvider(dialect: dialect).lockWaits(script)

        #expect(tables.unrecorded != nil)
        #expect(waits.omitsTableLocks == isOff && waits.tableLockSwitch == (isOff ? .performanceSchema : nil))
        #expect(waits.missingPrivilege == (isOff ? nil : "SELECT ON performance_schema.*"))
        #expect(waits.isRead)
    }

    /// The statements name what is off as `TableLockSwitch` spells it.
    @Test func whatIsOffIsSpeltAsItIsRead() throws {
        let tables = try #require(MySQLDialect().activity?.lockWaits.last)
        let probe = try #require(tables.unrecorded)
        #expect(probe.contains("'\(TableLockSwitch.performanceSchema.rawValue)' AS blocker_name"))
        for missing in TableLockSwitch.allCases { #expect(tables.statements[0].contains("'\(missing.rawValue)'")) }
    }

    // MARK: What the statements ask

    /// `INNODB_TRX` gives its times by the clock of the server's system and
    /// `NOW()` by the time zone of the session, which a server can set apart
    /// from its system's; the source is cited at the statements. Each age is
    /// counted on the system's clock.
    @Test func mysqlCountsAnAgeOnTheClockItsStartWasWrittenBy() throws {
        let dialect = MySQLDialect()
        let rows = try #require(dialect.activity?.lockWaits.first)
        let clock = "COALESCE(CONVERT_TZ(NOW(), @@session.time_zone, 'SYSTEM'), NOW())"
        let lists = [try #require(dialect.processListSQL()), try #require(dialect.activity?.current?.sql)]
        for statement in lists + rows.statements {
            let ages = statement.components(separatedBy: "TIMESTAMPDIFF(SECOND, ").dropFirst()
            #expect(!ages.isEmpty)
            for age in ages {
                let until = age.split(separator: ",", maxSplits: 1).last.map(String.init) ?? ""
                #expect(until.hasPrefix(" \(clock))"), "\(age.prefix(90))")
            }
        }
    }

    /// PostgreSQL hides from a login without pg_read_all_stats when a
    /// session of another role began, see `PostgresDialect.processListSQL()`,
    /// and the session cannot be told from a later one then. That comes
    /// before membership in pg_signal_backend, which alone would allow the
    /// signal.
    @Test func postgresNamesWhatALoginLacksToTellASessionFromALaterOne() throws {
        let list = try #require(PostgresDialect().processListSQL())
        let untold = try #require(list.range(of: "WHEN a.backend_start IS NULL THEN 'pg_read_all_stats'"))
        let member = try #require(list.range(of: "WHEN pg_has_role("))
        #expect(untold.lowerBound < member.lowerBound)
    }

    /// Two requests for a table that both wait are never each in the
    /// other's way: only an exclusive one comes first.
    @Test func aWaitingRequestForATableIsInTheWayOnlyWhereTheServerPutsItFirst() throws {
        let tables = try #require(MySQLDialect().activity?.lockWaits.last?.statements.first)
        let rule = "h.LOCK_STATUS = 'PENDING' AND h.LOCK_TYPE = 'EXCLUSIVE' AND w.LOCK_TYPE NOT IN ('EXCLUSIVE', 'SHARED_HIGH_PRIO')"
        #expect(tables.contains(rule))
        #expect(!tables.contains("h.LOCK_STATUS IN ('GRANTED', 'PENDING')"))
    }

    /// An answer is cut at 10,000 rows. Who holds a lock comes before who
    /// only waits in front, so the cut takes the latter.
    @Test func aCutAnswerKeepsWhoHoldsTheLock() throws {
        let dialects: [any SQLDialect] = [PostgresDialect(), MySQLDialect(), SQLServerDialect()]
        let statements = dialects.flatMap { $0.activity?.lockWaits.flatMap(\.statements) ?? [] }
        #expect(statements.count == 6)
        for statement in statements {
            let cutsLast = statement.hasSuffix("ORDER BY queued\nLIMIT 10000")
            let cutsFirst = statement.hasPrefix("SELECT TOP 10000 ") && statement.hasSuffix("ORDER BY queued")
            #expect(cutsLast || cutsFirst, "\(statement.suffix(70))")
        }
    }

    /// InnoDB's number of a transaction is not the name `XA ROLLBACK`
    /// takes, and a transaction the server rolls back by itself belongs to
    /// no session either without being prepared. Both are cited at the
    /// statements.
    @Test func mysqlGivesNoNameThatEndsNothing() throws {
        let rows = try #require(MySQLDialect().activity?.lockWaits.first)
        for statement in rows.statements {
            #expect(!statement.contains("b.trx_id, NULL) AS blocker_name"))
            #expect(statement.contains("WHEN b.trx_state = 'ROLLING BACK' THEN 'other'"))
        }
    }

    /// SQL Server shows its waiting tasks only with VIEW SERVER STATE. What
    /// could not be read is not the answer that nobody waits.
    @Test func whatCouldNotBeReadIsNotAnEmptyAnswer() async throws {
        let dialect = SQLServerDialect()
        let source = try #require(dialect.activity?.lockWaits.first)
        let script = ScriptedActivity()
        await script.fail(source.statements[0], with: .queryFailed(message: "The user does not have permission", code: 297))

        let refused = await DialectActivityProvider(dialect: dialect).lockWaits(script)
        #expect(refused == LockWaits(missingPrivilege: "VIEW SERVER STATE", isRead: false))

        // A view the server does not have is no refusal.
        let unknown = await DialectActivityProvider(dialect: dialect).lockWaits(ScriptedActivity())
        #expect(unknown == LockWaits(isRead: false))
    }
}
