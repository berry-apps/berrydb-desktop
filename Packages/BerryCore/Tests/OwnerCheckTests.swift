import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Stands in for macOS: records each question and answers all of them alike.
final class RecordingOwnerCheck: OwnerCheck, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [OwnerQuestion] = []
    private let isConfirmed: Bool

    init(_ isConfirmed: Bool) { self.isConfirmed = isConfirmed }

    var questions: [OwnerQuestion] { lock.withLock { asked } }

    func confirms(_ question: OwnerQuestion) async -> Bool {
        lock.withLock { asked.append(question) }
        return isConfirmed
    }
}

/// Answers only once the task that asks was cancelled, and then says yes, as
/// a finger on the sensor at that very moment would.
private struct ConfirmsAfterCancellation: OwnerCheck {
    let isOpen: AsyncStream<Void>.Continuation

    func confirms(_ question: OwnerQuestion) async -> Bool {
        isOpen.finish()
        for _ in 0..<2_000 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        if !Task.isCancelled { Issue.record("the task was not cancelled") }
        return true
    }
}

/// Approves, and takes it back when asked for the last time.
private struct ApprovesAndTakesBack: WritePrompter {
    let owner: RecordingOwnerCheck

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }

    func stillApproves(_ prompt: WritePrompt) async -> Bool {
        #expect(owner.questions.count == 1)
        return false
    }
}

@Suite("Owner of the Mac before writes")
struct OwnerCheckTests {
    private static let target = WriteTarget(sessionID: UUID(), connectionName: "Orders", databaseName: "appdb", driver: .postgres)

    private static func policy(
        _ level: WriteConfirmation? = nil, label: EnvironmentLabel? = nil, asksForOwner: Bool = true
    ) -> ProtectionPolicy {
        ProtectionPolicy(ConnectionProtection(label: label, confirmation: level, asksForOwner: asksForOwner), softDeletionConfirms: false)
    }

    private static func rows() -> WriteEstimate {
        .rowImport(RowImportEstimate(table: "people", rowCount: 5, tableContents: .holdsRows))
    }

    static let requests: [(WriteRequest, OwnerQuestion.Action)] = [
        (.sqlStatements(["INSERT INTO t VALUES (1)"], target: target), .changeData),
        (.sqlStatements(["SELECT 1", "DELETE FROM t WHERE id = 1"], target: target), .deleteData),
        (.sqlStatements(["TRUNCATE t"], target: target), .deleteData),
        (.sqlStatements(["ALTER TABLE t DROP COLUMN a"], target: target), .changeStructure),
        (.sqlStatements(["DROP TABLE t"], target: target), .dropObjects),
        (.sqlStatements(["GRANT SELECT ON t TO ann"], target: target), .changeAccounts),
        (.sqlStatements(["FROBNICATE t"], target: target), .runStatement),
        (.sqlStatements(["INSERT INTO t VALUES (1)", "UPDATE t SET a = 1 WHERE id = 1"], target: target), .changeData),
        (.sqlStatements(["INSERT INTO t VALUES (1)", "DROP TABLE u"], target: target), .severalStatements(2)),
        (.accountCreation(["CREATE USER ann"], highPrivileges: [], target: target), .changeAccounts),
        (.sqlStream(name: "dump.sql", byteCount: 1, target: target), .runFile),
        (.sqlStream(name: "people.csv", byteCount: 1, estimate: rows(), target: target), .importRows),
        (.classified([ClassifiedOperation(effect: .dataWrite(.delete, hasTopLevelWhere: true), display: "DEL k")], target: target), .deleteData),
        (.classified([ClassifiedOperation(effect: .schemaDrop(.server), display: "FLUSHALL")], target: target), .deleteData),
        (.classified([ClassifiedOperation(effect: .serverWide(.swapDatabases), display: "SWAPDB 0 1")], target: target), .runStatement),
        (.repeatedBatch(["INSERT INTO t VALUES (1)", "INSERT INTO t VALUES (1)"], counts: [2], target: target), .changeData),
        (.sqlStream(name: "shop", byteCount: 1, estimate: .bundle(documents: 5, replacing: ["orders"], dropsFirst: true), target: target), .runFile),
    ]

    /// Whatever level was chosen: a write that asks nothing would run without
    /// the owner.
    @Test(arguments: requests.indices, [nil, .never, .destructive, .everyWrite] as [WriteConfirmation?])
    func aRequestAsksOnceAndNeedsBothAnswers(index: Int, level: WriteConfirmation?) async {
        let (request, action) = Self.requests[index]
        for isConfirmed in [true, false] {
            let prompter = RecordingPrompter(.typeExpectedName), owner = RecordingOwnerCheck(isConfirmed)
            let approval = await OwnerAuthentication.$standIn.withValue(owner) {
                await ProtectionGate.authorize(request, policy: Self.policy(level), presenter: prompter)
            }
            #expect((approval != nil) == isConfirmed)
            #expect(prompter.prompts.count == 1)
            #expect(owner.questions == [OwnerQuestion(connectionName: "Orders", action: action)])
        }
    }

    @Test func aDeclinedOrMistypedRequestNeverReachesMacOS() async {
        let drop = WriteRequest.sqlStatements(["DROP TABLE t"], target: Self.target)
        for prompter in [RecordingPrompter(.decline), RecordingPrompter(.type("T"))] {
            let owner = RecordingOwnerCheck(true)
            let approval = await OwnerAuthentication.$standIn.withValue(owner) {
                await ProtectionGate.authorize(drop, policy: Self.policy(label: .production), presenter: prompter)
            }
            #expect(approval == nil)
            #expect(owner.questions.isEmpty)
        }
        let owner = RecordingOwnerCheck(true)
        let typed = await OwnerAuthentication.$standIn.withValue(owner) {
            await ProtectionGate.authorize(drop, policy: Self.policy(label: .production), presenter: RecordingPrompter(.typeExpectedName))
        }
        #expect(typed != nil)
        #expect(owner.questions.count == 1)
    }

    /// The owner can take long to confirm.
    @Test func anApprovalCanBeTakenBackAfterTheOwnerConfirmed() async {
        let owner = RecordingOwnerCheck(true)
        let approval = await OwnerAuthentication.$standIn.withValue(owner) {
            await ProtectionGate.authorize(
                .sqlStatements(["DELETE FROM t WHERE id = 1"], target: Self.target), policy: Self.policy(),
                presenter: ApprovesAndTakesBack(owner: owner)
            )
        }
        #expect(approval == nil && owner.questions.count == 1)
    }

    @Test func readsAskNobody() async {
        let owner = RecordingOwnerCheck(false), prompter = RecordingPrompter(.decline)
        let approval = await OwnerAuthentication.$standIn.withValue(owner) {
            await ProtectionGate.authorize(
                .sqlStatements(["SELECT * FROM t", "EXPLAIN SELECT 1"], target: Self.target),
                policy: Self.policy(), presenter: prompter
            )
        }
        #expect(approval != nil)
        #expect(owner.questions.isEmpty && prompter.prompts.isEmpty)
    }

    /// No test process installs the check of the app.
    @Test func withoutACheckOrAnyoneToAskNothingRuns() async {
        let write = WriteRequest.sqlStatements(["INSERT INTO t VALUES (1)"], target: Self.target)
        #expect(await ProtectionGate.authorize(write, policy: Self.policy(), presenter: RecordingPrompter(.typeExpectedName)) == nil)
        let unasked = await OwnerAuthentication.$standIn.withValue(RecordingOwnerCheck(true)) {
            await ProtectionGate.authorize(write, policy: Self.policy(), presenter: nil)
        }
        #expect(unasked == nil)
    }

    @Test func anAnswerForWorkThatWasCancelledDoesNotCount() async {
        let (opened, isOpen) = AsyncStream<Void>.makeStream()
        let work = Task {
            await OwnerAuthentication.$standIn.withValue(ConfirmsAfterCancellation(isOpen: isOpen)) {
                await OwnerAuthentication.confirms(OwnerQuestion(connectionName: "Orders", action: .changeData))
            }
        }
        for await _ in opened {}
        work.cancel()
        #expect(await work.value == false)
    }

    @Test func anApprovalCoversNoMoreThanWhatWasShown() async throws {
        let given = await OwnerAuthentication.$standIn.withValue(RecordingOwnerCheck(true)) {
            await ProtectionGate.authorize(
                .sqlStatements(["DELETE FROM t WHERE id = 1"], target: Self.target), policy: Self.policy(),
                presenter: RecordingPrompter(.typeExpectedName)
            )
        }
        let approval = try #require(given)
        func covers(_ sql: String) -> Bool {
            approval.covers(
                sql, operations: DangerGuard.classify(sql, driver: .postgres), sessionID: Self.target.sessionID, policy: Self.policy()
            )
        }
        #expect(!covers("DELETE FROM t WHERE id = 2"))
        #expect(covers("DELETE FROM t WHERE id = 1"))
        #expect(!covers("DELETE FROM t WHERE id = 1"))
    }

    // MARK: The option turned on or off

    @Test func anApprovalWithoutTheOwnerIsNotEnoughOnceTheyAreNeeded() {
        let without = Self.policy(.everyWrite, asksForOwner: false), with = Self.policy(.everyWrite)
        #expect(!with.isMet(by: without))
        #expect(without.isMet(by: with))
    }

    @Test func anOpenConnectionTakesTheOptionOverAndKeepsIt() {
        let on = ConnectionProtection(confirmation: .never, asksForOwner: true), off = ConnectionProtection(confirmation: .never)
        #expect(off.tightened(by: on).asksForOwner)
        #expect(on.tightened(by: off).asksForOwner)
        #expect(!off.tightened(by: off).asksForOwner)
        #expect(on.confirmation == .everyWrite && off.confirmation == .never)
    }

    // MARK: Sent to the server

    private static func session(_ connection: RecordedConnection, _ protection: ConnectionProtection) -> Session {
        Session(
            id: UUID(), profileID: nil, protection: protection, config: ConnectionConfig(driver: .sqlserver, name: "Orders"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: SQLiteDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    @Test(arguments: [true, false])
    func aStatementIsSentOnlyOnceTheOwnerConfirmed(isConfirmed: Bool) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(connection, ConnectionProtection(confirmation: .never, asksForOwner: true))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let owner = RecordingOwnerCheck(isConfirmed)
        try await OwnerAuthentication.$standIn.withValue(owner) {
            for try await _ in QueryService.execute("SELECT 1", on: session, recordHistory: false) {}
            #expect(owner.questions.isEmpty)
            let sql = ["INSERT INTO t VALUES (1)", "INSERT INTO t VALUES (2)"]
            let approval = await QueryService.authorize(sql, on: session, presenter: RecordingPrompter(.typeExpectedName))
            #expect((approval != nil) == isConfirmed)
            guard let approval else { return }
            for statement in sql {
                for try await _ in QueryService.execute(statement, on: session, recordHistory: false, authorization: approval) {}
            }
        }
        #expect(owner.questions.count == 1)
        #expect(connection.statements.filter { $0.contains("INSERT") }.count == (isConfirmed ? 2 : 0))
    }

    /// The option comes on in another window while an approved run waits.
    @Test func aRunApprovedBeforeTheOptionCameOnIsNotSent() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = Self.session(connection, ConnectionProtection(confirmation: .everyWrite))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let sql = "DELETE FROM t WHERE id = 1"
        let given = await QueryService.authorize([sql], on: session, presenter: RecordingPrompter(.typeExpectedName))
        let approval = try #require(given)
        session.tightenProtection(by: ConnectionProtection(asksForOwner: true))
        await #expect(throws: DriverError.self) {
            try await OwnerAuthentication.$standIn.withValue(RecordingOwnerCheck(false)) {
                for try await _ in QueryService.execute(sql, on: session, recordHistory: false, authorization: approval) {}
            }
        }
        #expect(!connection.statements.contains { $0.contains("DELETE") })
    }
}
