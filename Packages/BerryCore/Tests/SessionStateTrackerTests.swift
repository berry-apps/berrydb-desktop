import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("Session state tracker")
struct SessionStateTrackerTests {
    private typealias State = SessionStateTracker.State

    @Test(arguments: [
        "CREATE TEMP TABLE x (a int)",
        "create temporary table x (a int)",
        "CREATE OR REPLACE TEMP VIEW v AS SELECT 1",
        "CREATE GLOBAL TEMPORARY TABLE x (a int)",
        "SELECT * INTO TEMP t FROM orders",
        "select a into temporary table t from b",
        "SET search_path TO app, public",
        "SET SESSION search_path = app",
        "SET SCHEMA 'app'",
        "SET SESSION SCHEMA 'app'",
        "SET ROLE reporting",
        "SET SESSION AUTHORIZATION alice",
        "USE shop",
        "ATTACH DATABASE 'other.db' AS other",
        "PREPARE q AS SELECT 1",
        "DECLARE c CURSOR FOR SELECT 1",
        "/* setup */ CREATE TEMP TABLE x (a int)",
        "-- scratch\nUSE shop",
        "# scratch\nUSE shop",
        "/* outer /* nested */ still a comment */ USE shop",
    ])
    func aStatementThatLeavesStateOnTheConnectionIsSticky(_ sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded(sql, sessionID: session)
        tracker.recordSucceeded("COMMIT", sessionID: session)

        #expect(tracker.state(for: session) == State(hasSessionLocalState: true, hasOpenTransaction: false))
    }

    // MARK: Settings a plan depends on

    /// `State` says nothing of them, so a read the assistant runs still goes
    /// to the read-only connection.
    @Test(arguments: [
        (DriverID.postgres, "SET enable_seqscan = off"), (.postgres, "set session work_mem to '1GB'"),
        (.postgres, "RESET ALL"), (.postgres, "LOAD 'auto_explain'"), (.postgres, "SELECT 1; SET jit = off"),
        (.mysql, "SET optimizer_switch = 'index_merge=off'"), (.mysql, "SET @id = 5"),
        (.mysql, "/*!40101 SET sql_mode = '' */"), (.mysql, "LOCK TABLES t READ"),
        (.sqlite, "PRAGMA case_sensitive_like = ON"), (.sqlite, "ANALYZE"), (.libsql, "ANALYZE t"),
        (.sqlserver, "SET FORCEPLAN ON"), (.sqlserver, "SELECT 1 SET ROWCOUNT 5"),
        (.sqlserver, "SET QUOTED_IDENTIFIER, ANSI_NULLS OFF"), (.sqlserver, "SET LANGUAGE French"),
        (.sqlserver, "SET TRANSACTION ISOLATION LEVEL SNAPSHOT"), (.sqlserver, "EXECUTE AS USER = 'reader'"),
    ])
    func aChangedSettingIsRemembered(driver: DriverID, sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded(sql, sessionID: session, driver: driver)

        #expect(tracker.hasChangedSettings(sessionID: session))
        #expect(!tracker.state(for: session).isHiddenFromOtherConnections)
        tracker.forget(sessionID: session)
        #expect(!tracker.hasChangedSettings(sessionID: session))
    }

    @Test(arguments: [
        (DriverID.postgres, "SELECT 1"), (.postgres, "UPDATE t SET a = 1"), (.postgres, "ANALYZE t"),
        (.mysql, "LOAD DATA INFILE 'x' INTO TABLE t"), (.mysql, "SET autocommit = 1"), (.mysql, "ANALYZE TABLE t"),
        (.sqlite, "PRAGMA table_info(t)"),
        (.sqlserver, "UPDATE t SET a = 1, t.b = 2"), (.sqlserver, "DECLARE @id INT SET @id = 5"),
        (.sqlserver, "UPDATE t SET [a] = 1"), (.sqlserver, "UPDATE t SET t.a += 1"), (.sqlserver, "SET NOCOUNT ON"),
        (.sqlserver, "SET IDENTITY_INSERT dbo.t ON"), (.sqlserver, "EXEC dbo.report"),
        (.sqlserver, "ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES u ON DELETE SET NULL ON UPDATE SET DEFAULT"),
        (.sqlserver, "CREATE PROCEDURE p WITH EXECUTE AS OWNER AS SET FORCEPLAN ON"),
    ])
    func whatChangesNoSettingIsNotRemembered(driver: DriverID, sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded(sql, sessionID: session, driver: driver)

        #expect(!tracker.hasChangedSettings(sessionID: session))
    }

    @Test(arguments: [
        "BEGIN", "begin;", "BEGIN WORK", "BEGIN IMMEDIATE", "BEGIN TRANSACTION", "START TRANSACTION",
        "start transaction read write",
    ])
    func aStatementThatOpensATransactionIsTracked(_ sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded(sql, sessionID: session)

        #expect(tracker.state(for: session) == State(hasSessionLocalState: false, hasOpenTransaction: true))
    }

    /// With autocommit off, MySQL keeps a transaction open from the next
    /// statement on; turning it back on commits that transaction. Verified
    /// against MySQL 8.4.11 and MariaDB 11.8.9, which accept each spelling.
    @Test(arguments: [
        "SET autocommit = 0", "SET autocommit=0", "set autocommit = OFF", "SET autocommit = FALSE",
        "SET SESSION autocommit = 0", "SET LOCAL autocommit = 0", "SET @@autocommit = 0", "SET @@session.autocommit = off",
    ])
    func turningAutocommitOffOpensATransaction(_ sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded(sql, sessionID: session)

        #expect(tracker.state(for: session) == State(hasOpenTransaction: true, isAutocommitOff: true))
    }

    /// With autocommit still off, the server opens the next transaction as
    /// soon as one ends, so the session stays hidden whatever COMMIT or
    /// ROLLBACK do in between
    /// (https://dev.mysql.com/doc/refman/8.4/en/commit.html).
    @Test(arguments: [
        "COMMIT", "ROLLBACK", "SELECT 1; COMMIT", "COMMIT; COMMIT", "ROLLBACK; SELECT 1; COMMIT",
    ])
    func autocommitOffStaysHiddenAfterATransactionEnds(_ end: String) {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("SET autocommit = 0", sessionID: session)

        tracker.recordSucceeded(end, sessionID: session)

        #expect(tracker.state(for: session).isHiddenFromOtherConnections)
    }

    @Test func autocommitOffInTheSameTextAsTheCommitStaysHidden() {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded("SET autocommit = 0; SELECT 1; COMMIT", sessionID: session)

        #expect(tracker.state(for: session).isHiddenFromOtherConnections)
    }

    @Test func turningAutocommitBackOnAfterACommitReleasesTheSession() {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("SET autocommit = 0", sessionID: session)
        tracker.recordSucceeded("COMMIT", sessionID: session)

        tracker.recordSucceeded("SET autocommit = 1", sessionID: session)

        #expect(!tracker.state(for: session).isHiddenFromOtherConnections)
    }

    @Test(arguments: ["SET SESSION autocommit = OFF", "SET @@autocommit=0", "set autocommit=false"])
    func autocommitOffSpellingsStayHiddenAfterACommit(_ off: String) {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded(off, sessionID: session)

        tracker.recordSucceeded("COMMIT", sessionID: session)

        #expect(tracker.state(for: session).isHiddenFromOtherConnections)
    }

    /// Autocommit never touched: a plain transaction is visible to others
    /// again once it ends.
    @Test func aPlainTransactionWithAutocommitUntouchedEndsVisible() {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded("BEGIN", sessionID: session)
        tracker.recordSucceeded("COMMIT", sessionID: session)

        #expect(!tracker.state(for: session).isHiddenFromOtherConnections)
    }

    @Test(arguments: ["SET autocommit = 1", "SET autocommit=ON", "set @@autocommit = true"])
    func turningAutocommitBackOnClearsIt(_ sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("SET autocommit = 0", sessionID: session)

        tracker.recordSucceeded(sql, sessionID: session)

        #expect(tracker.state(for: session) == State())
    }

    /// `SET autocommit = 1` commits only when autocommit was off
    /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html), so
    /// inside a transaction opened with autocommit on it ends nothing.
    @Test func turningAutocommitOnWhileItIsOnKeepsTheTransactionOpen() {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("BEGIN", sessionID: session)

        tracker.recordSucceeded("SET autocommit = 1", sessionID: session)

        #expect(tracker.state(for: session) == State(hasOpenTransaction: true))
    }

    @Test(arguments: [
        "COMMIT", "commit;", "ROLLBACK", "ROLLBACK WORK", "END", "END TRANSACTION", "ABORT",
        "COMMIT AND NO CHAIN", "ROLLBACK AND NO CHAIN", "ROLLBACK WORK AND NO CHAIN",
    ])
    func aStatementThatEndsTheTransactionClearsIt(_ sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("BEGIN", sessionID: session)

        tracker.recordSucceeded(sql, sessionID: session)

        #expect(tracker.state(for: session) == State())
    }

    /// Rolling back to a savepoint, or ending with AND CHAIN, leaves a
    /// transaction open on the connection.
    @Test(arguments: [
        "ROLLBACK TO SAVEPOINT s1", "ROLLBACK TO s1", "rollback work to savepoint s1",
        "COMMIT AND CHAIN", "ROLLBACK AND CHAIN", "ROLLBACK WORK AND CHAIN",
    ])
    func endingASavepointOrChainingKeepsTheTransactionOpen(_ sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("BEGIN", sessionID: session)

        tracker.recordSucceeded(sql, sessionID: session)

        #expect(tracker.state(for: session).hasOpenTransaction)
    }

    @Test(arguments: [
        "SELECT * FROM orders",
        "SELECT 'create temp table x' AS note",
        "SELECT 'a INTO TEMP b' AS note",
        "/* USE shop */ SELECT 1",
        "-- USE shop\nSELECT 1",
        "SELECT 1 -- INTO TEMP t",
        "SELECT 1 /* INTO TEMP t */",
        "SELECT \"use\" FROM t",
        "SELECT a INTO t2 FROM t",
        "INSERT INTO t VALUES (1)",
        "CREATE TABLE t (a int)",
        "SET TIME ZONE 'UTC'",
        "SET GLOBAL autocommit = 0",
        "SAVEPOINT s1",
        "EXPLAIN SELECT 1",
        "",
    ])
    func otherStatementsChangeNothing(_ sql: String) {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded(sql, sessionID: session)

        #expect(tracker.state(for: session) == State())
    }

    @Test func theStatementsOfOneTextApplyInOrder() {
        let tracker = SessionStateTracker()
        let committed = UUID()
        let reopened = UUID()
        let scratch = UUID()

        tracker.recordSucceeded("BEGIN; INSERT INTO t VALUES (1); COMMIT;", sessionID: committed)
        tracker.recordSucceeded("COMMIT; BEGIN", sessionID: reopened)
        tracker.recordSucceeded("CREATE TEMP TABLE x (a int); SELECT 1", sessionID: scratch)

        #expect(tracker.state(for: committed) == State())
        #expect(tracker.state(for: reopened) == State(hasSessionLocalState: false, hasOpenTransaction: true))
        #expect(tracker.state(for: scratch) == State(hasSessionLocalState: true, hasOpenTransaction: false))
    }

    @Test func sessionsAreTrackedApartAndForgottenWhenTheyClose() {
        let tracker = SessionStateTracker()
        let first = UUID()
        let second = UUID()

        tracker.recordSucceeded("USE shop", sessionID: first)
        #expect(tracker.state(for: second) == State())

        tracker.forget(sessionID: first)
        #expect(tracker.state(for: first) == State())
    }

    /// Every supported server runs a comment for a version this old.
    @Test(arguments: [
        "BEGIN", "START TRANSACTION READ ONLY", "COMMIT", "COMMIT AND CHAIN", "ROLLBACK", "ROLLBACK TO SAVEPOINT a",
        "SET autocommit = 0", "SET @@session.autocommit=0", "SET SESSION AUTOCOMMIT = ON", "SET autocommit = 1",
        "SET sql_mode = 'autocommit = 0'", "USE shop", "CREATE TEMPORARY TABLE x (a int)", "PREPARE s FROM 'SELECT 1'",
        "SELECT 1 COMMIT", "SAVEPOINT a", "DROP TABLE t",
    ])
    func aTextInAMySQLCommentIsReadLikeTheText(_ sql: String) {
        for before in ["SELECT 1", "BEGIN", "SET autocommit = 0"] {
            let states = [sql, "/*!50100 \(sql) */", "/*! \(sql) */;", "-- a\n/*!50100 \(sql)*/ # b"].map { text in
                let tracker = SessionStateTracker()
                let session = UUID()
                tracker.recordSucceeded(before, sessionID: session, driver: .mysql)
                tracker.recordSucceeded(text, sessionID: session, driver: .mysql)
                return tracker.state(for: session)
            }
            #expect(Set(states.map { "\($0)" }).count == 1, "after \(before): \(states)")
        }
    }

    /// The server takes one statement at a time, so what follows a `;` here
    /// is the body of the trigger.
    @Test func theBodyOfATriggerInACommentIsNotRun() {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("BEGIN", sessionID: session, driver: .mysql)
        tracker.recordSucceeded(
            "/*!50003 CREATE*/ /*!50017 DEFINER=`a`@`b`*/ /*!50003 TRIGGER g AFTER INSERT ON t FOR EACH ROW "
                + "BEGIN SET @a = 1; ROLLBACK; END */",
            sessionID: session, driver: .mysql
        )
        #expect(tracker.state(for: session) == State(hasOpenTransaction: true))
    }

    /// Reading on another connection is wrong when the comment was run, and
    /// reading on this one is right either way.
    @Test func sessionStateInASkippableCommentCounts() {
        for sql in ["/*!80000 USE shop */", "/*M!100100 CREATE TEMPORARY TABLE x (a int) */"] {
            let tracker = SessionStateTracker()
            let session = UUID()
            tracker.recordSucceeded(sql, sessionID: session, driver: .mysql)
            #expect(tracker.state(for: session) == State(hasSessionLocalState: true), "\(sql)")
        }
    }

    @Test func otherEnginesReadNoCommandInAComment() {
        for driver in [DriverID.postgres, .sqlite] {
            let tracker = SessionStateTracker()
            let session = UUID()
            tracker.recordSucceeded("/*!50100 BEGIN */ SELECT 1", sessionID: session, driver: driver)
            #expect(tracker.state(for: session) == State())
        }
    }

    @Test func serverNoneKeepsAutocommitOff() {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordSucceeded("SET autocommit = 0", sessionID: session)
        tracker.recordServerTransactionState(.open, sessionID: session)
        tracker.recordServerTransactionState(.none, sessionID: session)

        #expect(tracker.state(for: session) == State(isAutocommitOff: true))
    }

    @Test func serverOpenRecordsTheTransaction() {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordServerTransactionState(.open, sessionID: session)
        #expect(tracker.state(for: session) == State(hasOpenTransaction: true))
    }

    @Test func serverNoneOnASessionWithNothingRecordedAddsNoEntry() {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordServerTransactionState(.none, sessionID: session)
        #expect(!tracker.isTracking(sessionID: session))
    }

    @Test func serverUnknownKeepsWhatTheKeywordsSaid() {
        let tracker = SessionStateTracker()
        let session = UUID()

        tracker.recordServerTransactionState(.unknown, sessionID: session)
        #expect(!tracker.isTracking(sessionID: session))

        tracker.recordSucceeded("BEGIN", sessionID: session)
        tracker.recordServerTransactionState(.unknown, sessionID: session)
        #expect(tracker.state(for: session) == State(hasOpenTransaction: true))
    }
}

/// T-SQL read with the engine known. What the server reports about its
/// transactions is recorded separately and wins over these keywords.
@Suite("Session state tracker on T-SQL")
struct TransactSQLSessionStateTests {
    private typealias State = SessionStateTracker.State

    private func state(after texts: String..., driver: DriverID = .sqlserver) -> State {
        let tracker = SessionStateTracker()
        let session = UUID()
        for text in texts { tracker.recordSucceeded(text, sessionID: session, driver: driver) }
        return tracker.state(for: session)
    }

    @Test(arguments: [
        "CREATE TABLE #t (id int)",
        "create table ##shared (id int)",
        "CREATE TABLE [#t] (id int)",
        "CREATE TABLE tempdb..#t (id int)",
        "CREATE TABLE [dbo].[#t] (id int)",
        "CREATE TABLE [tempdb]..[#t] (id int)",
        "SET NOCOUNT ON\nCREATE TABLE #t (id int)",
        "IF OBJECT_ID('tempdb..#t') IS NOT NULL DROP TABLE #t CREATE TABLE #t (id int)",
        "CREATE PROCEDURE #p AS SELECT 1",
        "CREATE PROCEDURE dbo.#p AS SELECT 1",
        "CREATE OR ALTER PROC [dbo].[#p] AS SELECT 1",
        "INSERT INTO #t VALUES (1)",
    ])
    func tsqlHashTempTableIsSessionLocal(_ sql: String) {
        #expect(state(after: sql, "SELECT 1") == State(hasSessionLocalState: true))
    }

    @Test(arguments: [
        "SELECT * INTO #t FROM orders",
        "select a into [#t] from orders",
        "SELECT * INTO [tempdb].[dbo].[#t] FROM orders",
        "WITH o AS (SELECT 1 AS a) SELECT a INTO ##t FROM o",
        "DECLARE @day date = '2026-01-01'\nSELECT * INTO #t FROM orders WHERE day = @day",
    ])
    func tsqlSelectIntoHashTableIsSessionLocal(_ sql: String) {
        #expect(state(after: sql) == State(hasSessionLocalState: true))
    }

    @Test(arguments: [
        "SET IMPLICIT_TRANSACTIONS ON", "set implicit_transactions on;", "SET NOCOUNT, IMPLICIT_TRANSACTIONS ON",
        "SET NOCOUNT ON SET IMPLICIT_TRANSACTIONS ON", "SET ANSI_DEFAULTS ON",
    ])
    func tsqlImplicitTransactionsOnIsAutocommitOff(_ sql: String) {
        #expect(state(after: sql) == State(hasOpenTransaction: true, isAutocommitOff: true))
        #expect(state(after: sql, "COMMIT").isHiddenFromOtherConnections)
    }

    /// Unlike MySQL's `SET autocommit = 1`, turning the option off commits
    /// nothing.
    @Test func tsqlImplicitTransactionsOffKeepsTheTransactionUntilItEnds() {
        let on = "SET IMPLICIT_TRANSACTIONS ON"
        let off = "SET IMPLICIT_TRANSACTIONS OFF"
        #expect(state(after: on, "INSERT INTO t VALUES (1)", off) == State(hasOpenTransaction: true))
        #expect(state(after: on, off, "ROLLBACK") == State())
        #expect(state(after: off) == State())
        #expect(state(after: on, "IF @@TRANCOUNT = 0 SET IMPLICIT_TRANSACTIONS OFF").isAutocommitOff)
    }

    /// The server saw no transaction before the statement that opened one,
    /// and nothing asks it after a statement whose text names none.
    @Test func tsqlImplicitTransactionsOffAssumesATransactionTheServerWasNotAskedAbout() {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("SET IMPLICIT_TRANSACTIONS ON", sessionID: session, driver: .sqlserver)
        tracker.recordServerTransactionState(.none, sessionID: session)
        tracker.recordSucceeded("INSERT INTO t VALUES (1)", sessionID: session, driver: .sqlserver)

        tracker.recordSucceeded("SET IMPLICIT_TRANSACTIONS OFF", sessionID: session, driver: .sqlserver)

        #expect(tracker.state(for: session) == State(hasOpenTransaction: true))
    }

    @Test(arguments: [
        ("SAVE TRANSACTION s1", "ROLLBACK TRANSACTION s1"),
        ("save tran s1", "rollback tran s1"),
        ("SAVE TRAN [s1]", "ROLLBACK TRAN s1;"),
        ("INSERT INTO t VALUES (1) SAVE TRAN s1", "ROLLBACK TRAN s1 SELECT 1"),
        ("SAVE TRAN @name", "ROLLBACK TRAN @name"),
    ])
    func tsqlRollbackToSavepointKeepsTransactionOpen(_ save: String, _ rollback: String) {
        #expect(state(after: "BEGIN TRANSACTION", save, rollback) == State(hasOpenTransaction: true))
        #expect(state(after: "BEGIN TRANSACTION; \(save); \(rollback)") == State(hasOpenTransaction: true))
        #expect(state(after: "BEGIN TRANSACTION", save, rollback, "ROLLBACK TRANSACTION") == State())
    }

    /// Savepoint names are case sensitive on every server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/save-transaction-transact-sql),
    /// and end with their transaction.
    @Test(arguments: [
        ["BEGIN TRAN work", "ROLLBACK TRAN work"],
        ["BEGIN TRAN", "SAVE TRAN s1", "ROLLBACK TRAN S1"],
        ["BEGIN TRAN", "SAVE TRAN s1", "COMMIT", "BEGIN TRAN s1", "ROLLBACK TRAN s1"],
        ["BEGIN TRAN", "SAVE TRAN s1", "ROLLBACK TRAN SELECT 1"],
    ])
    func tsqlRollbackToAnyOtherNameEndsTheTransaction(_ texts: [String]) {
        let tracker = SessionStateTracker()
        let session = UUID()
        for text in texts { tracker.recordSucceeded(text, sessionID: session, driver: .sqlserver) }

        #expect(tracker.state(for: session) == State())
    }

    @Test func tsqlSavepointsEndWhenTheServerReportsNoTransaction() {
        let tracker = SessionStateTracker()
        let session = UUID()
        tracker.recordSucceeded("BEGIN TRAN; SAVE TRAN s1", sessionID: session, driver: .sqlserver)
        tracker.recordServerTransactionState(.none, sessionID: session)

        tracker.recordSucceeded("BEGIN TRAN s1", sessionID: session, driver: .sqlserver)
        tracker.recordSucceeded("ROLLBACK TRAN s1", sessionID: session, driver: .sqlserver)

        #expect(tracker.state(for: session) == State())
    }

    /// Whether the COMMIT or the ROLLBACK of a branch ran cannot be read
    /// from the text, so neither counts as the end.
    @Test(arguments: [
        "BEGIN TRY BEGIN TRAN INSERT INTO t VALUES (1) END TRY BEGIN CATCH ROLLBACK END CATCH",
        "BEGIN TRY BEGIN TRANSACTION; INSERT INTO t VALUES (1); END TRY BEGIN CATCH; ROLLBACK; END CATCH",
        "BEGIN TRY\n  BEGIN TRAN;\n  INSERT INTO t VALUES (1);\n  COMMIT;\nEND TRY\nBEGIN CATCH\n  ROLLBACK;\nEND CATCH",
        "BEGIN TRAN; IF @@ERROR <> 0 ROLLBACK",
        "SET NOCOUNT ON BEGIN TRAN INSERT INTO t VALUES (1)",
        "BEGIN DISTRIBUTED TRANSACTION",
        "BEGIN SELECT 1 END",
    ])
    func tsqlBeginTryWithTranOpensTransaction(_ sql: String) {
        #expect(state(after: sql) == State(hasOpenTransaction: true))
    }

    /// `END` closes a block in T-SQL; PostgreSQL and SQLite read it as COMMIT.
    @Test func tsqlEndDoesNotEndTheTransaction() {
        #expect(state(after: "BEGIN TRAN", "BEGIN SELECT 1; END") == State(hasOpenTransaction: true))
        #expect(state(after: "BEGIN", "END", driver: .postgres) == State())
    }

    @Test(arguments: [
        "SET SHOWPLAN_XML ON", "SET SHOWPLAN_ALL ON", "set showplan_text on", "SET STATISTICS XML ON",
        "SET STATISTICS PROFILE ON", "SET NOEXEC ON", "SET PARSEONLY ON", "SET FMTONLY ON", "SET NOCOUNT, NOEXEC ON",
        "SET NOCOUNT ON; SET NOEXEC ON",
    ])
    func showplanIsSessionLocal(_ sql: String) {
        #expect(state(after: sql) == State(hasSessionLocalState: true))
    }

    @Test(arguments: ["USE shop", "SELECT 1 USE shop", "DECLARE c CURSOR FOR SELECT 1"])
    func tsqlDatabaseAndCursorAreSessionLocal(_ sql: String) {
        #expect(state(after: sql) == State(hasSessionLocalState: true))
    }

    @Test(arguments: [
        "SELECT * FROM orders",
        "SELECT 'CREATE TABLE #t' AS note",
        "SELECT 1 /* BEGIN TRAN */ -- INTO #t",
        "SELECT COUNT(*) AS [# orders] FROM orders",
        "INSERT INTO t2 SELECT o.[# orders] FROM dbo.o AS o",
        "SELECT a INTO t2 FROM t",
        "CREATE TABLE t (id int)",
        "DECLARE @total int = 1; SELECT @total",
        "UPDATE t SET a = 1",
        "SET NOCOUNT ON",
        "SET XACT_ABORT ON",
        "SET SHOWPLAN_XML OFF",
        "SET STATISTICS IO, TIME ON",
        "SET TRANSACTION ISOLATION LEVEL SNAPSHOT",
        "ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES u (a) ON DELETE SET NULL ON UPDATE CASCADE",
        "SELECT * FROM t OPTION (USE HINT ('FORCE_ORDER'))",
        "SELECT [begin], [commit] FROM t",
        "",
    ])
    func otherTSQLChangesNothing(_ sql: String) {
        #expect(state(after: sql) == State())
    }

    /// Creating a routine runs none of its body.
    @Test(arguments: [
        "CREATE PROCEDURE p AS BEGIN TRAN; CREATE TABLE #t (id int); COMMIT; BEGIN TRAN",
        "CREATE OR ALTER PROC dbo.p AS SELECT * INTO #t FROM orders",
        "ALTER TRIGGER tr ON t AFTER INSERT AS SAVE TRAN s; SET NOEXEC ON",
        "/* v2 */ CREATE FUNCTION f() RETURNS int AS BEGIN RETURN 1 END",
    ])
    func tsqlRoutineDefinitionChangesNothing(_ sql: String) {
        #expect(state(after: sql) == State())
    }

    /// `#` is PostgreSQL's bitwise XOR
    /// (https://www.postgresql.org/docs/current/functions-math.html) and
    /// opens a comment in MySQL.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .libsql])
    func postgresHashOperatorIsNotTempTable(_ driver: DriverID) {
        #expect(state(after: "SELECT flags #mask FROM t", driver: driver) == State())
        #expect(state(after: "SELECT a #b INTO t2 FROM t", driver: driver) == State())
    }

    /// Naming another engine changes nothing in how its keywords read, and
    /// the T-SQL forms mean nothing there.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .libsql])
    func otherEnginesReadTheirKeywordsAsBefore(_ driver: DriverID) {
        let expected: [(String, State)] = [
            ("CREATE TEMP TABLE x (a int)", State(hasSessionLocalState: true)),
            ("SET search_path TO app", State(hasSessionLocalState: true)),
            ("DECLARE c CURSOR FOR SELECT 1", State(hasSessionLocalState: true)),
            ("SET autocommit = 0", State(hasOpenTransaction: true, isAutocommitOff: true)),
            ("SET autocommit = 0; SET autocommit = 1", State()),
            ("BEGIN", State(hasOpenTransaction: true)),
            ("BEGIN; END", State()),
            ("BEGIN; ROLLBACK TO s1", State(hasOpenTransaction: true)),
            ("BEGIN; SAVE TRAN s1; ROLLBACK TRAN s1", State()),
            ("CREATE TABLE #t (a int)", State()),
            ("SET IMPLICIT_TRANSACTIONS ON", State()),
            ("SET SHOWPLAN_XML ON", State()),
        ]
        for (text, state) in expected {
            #expect(self.state(after: text, driver: driver) == state, "\(text)")
        }
    }
}

/// `QueryService` is the path every statement on a session's own connection
/// takes, so it is where the tracker learns what that connection holds.
@Suite("QueryService and the session state tracker")
struct QueryServiceSessionStateTests {
    private func withSQLiteSession(_ body: (Session) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-state-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let manager = ConnectionManager()
        let session = try await manager.open(.sqlite(path: path))
        do {
            try await body(session)
        } catch {
            await manager.close(session.id)
            SessionStateTracker.shared.forget(sessionID: session.id)
            try? FileManager.default.removeItem(atPath: path)
            throw error
        }
        await manager.close(session.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        try? FileManager.default.removeItem(atPath: path)
    }

    @Test func aStatementThatSucceededOnTheSessionConnectionIsRecorded() async throws {
        try await withSQLiteSession { session in
            for try await _ in QueryService.execute("CREATE TEMP TABLE scratch (a INTEGER)", on: session, recordHistory: false) {}

            #expect(SessionStateTracker.shared.state(for: session.id).hasSessionLocalState)
        }
    }

    @Test func aStatementThatFailedIsNotRecorded() async throws {
        try await withSQLiteSession { session in
            await #expect(throws: (any Error).self) {
                for try await _ in QueryService.execute("CREATE TEMP TABLE broken (", on: session, recordHistory: false) {}
            }

            #expect(SessionStateTracker.shared.state(for: session.id) == SessionStateTracker.State())
        }
    }

    /// A statement sent to another connection keeps auto-LIMIT, and leaves
    /// nothing on the session's own connection for the tracker to record.
    @Test func aStatementRunElsewhereKeepsAutoLimitAndIsNotRecorded() async throws {
        try await withSQLiteSession { session in
            let received = ReceivedStatements()
            let elsewhere: QueryService.StatementRunner = { sql in
                received.append(sql)
                return AsyncThrowingStream { continuation in
                    continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                    continuation.finish()
                }
            }

            for try await _ in QueryService.execute("SELECT * FROM t", on: session, recordHistory: false, via: elsewhere) {}
            for try await _ in QueryService.execute("CREATE TEMP TABLE elsewhere (a INTEGER)", on: session, recordHistory: false, via: elsewhere) {}

            #expect(received.values == ["SELECT * FROM t LIMIT 1000", "CREATE TEMP TABLE elsewhere (a INTEGER)"])
            #expect(SessionStateTracker.shared.state(for: session.id) == SessionStateTracker.State())
            await #expect(throws: (any Error).self) {
                for try await _ in session.connection.execute("SELECT * FROM elsewhere") {}
            }
        }
    }
}

private final class ReceivedStatements: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [String] = []

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func append(_ sql: String) {
        lock.lock()
        received.append(sql)
        lock.unlock()
    }
}