import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// What a level chosen for a connection asks. What a connection without one
/// asks is held by `ProtectionBaselineTests`.
@Suite("Chosen confirmation levels")
struct ConfirmationLevelTests {
    private static let target = WriteTarget(
        sessionID: UUID(), connectionName: "Orders", databaseName: "appdb", driver: .postgres
    )

    private static func policy(
        _ level: WriteConfirmation?, label: EnvironmentLabel? = .staging, soft: Bool = false
    ) -> ProtectionPolicy {
        ProtectionPolicy(ConnectionProtection(label: label, confirmation: level), softDeletionConfirms: soft)
    }

    private static func level(_ statements: String..., policy: ProtectionPolicy) -> DangerLevel {
        ProtectionGate.level(for: statements.map { DangerGuard.classify($0, driver: .postgres) }, policy: policy, target: target)
    }

    /// The app-wide switch is off in all of these: a chosen level wins.
    @Test(arguments: [
        ("SELECT 1", .safe, .safe),
        ("INSERT INTO t VALUES (1)", .safe, .confirm(.write)),
        ("UPDATE t SET a = 1 WHERE id = 1", .safe, .confirm(.write)),
        ("CREATE TABLE t (id int)", .safe, .confirm(.write)),
        ("GRANT SELECT ON t TO ann", .safe, .confirm(.write)),
        ("FROBNICATE t", .safe, .confirm(.unrecognized)),
        ("UPDATE t SET a = 1", .confirm(.updateWithoutWhere), .confirm(.updateWithoutWhere)),
        ("DELETE FROM t WHERE id = 1", .confirm(.deleteData), .confirm(.write)),
        ("DELETE FROM t", .confirm(.deleteWithoutWhere), .confirm(.deleteWithoutWhere)),
        ("DROP TABLE t", .confirm(.dropObject), .confirm(.dropObject)),
        ("TRUNCATE t", .confirm(.truncateTable), .confirm(.truncateTable)),
        ("ALTER TABLE t DROP COLUMN a", .confirm(.dropColumn), .confirm(.dropColumn)),
    ] as [(String, DangerLevel, DangerLevel)])
    func oneStatement(sql: String, destructive: DangerLevel, everyWrite: DangerLevel) {
        #expect(Self.level(sql, policy: Self.policy(.never)) == .safe)
        #expect(Self.level(sql, policy: Self.policy(.destructive)) == destructive)
        #expect(Self.level(sql, policy: Self.policy(.everyWrite)) == everyWrite)
        #expect(Self.level(sql, policy: Self.policy(.destructive)) == Self.level(sql, policy: Self.policy(nil, soft: true)))
    }

    /// Both reach beyond the user's own data.
    @Test(arguments: WriteConfirmation.allCases)
    func endingASessionAndDroppingAnAccountAskAtEveryLevel(level: WriteConfirmation) {
        #expect(Self.level("SELECT pg_terminate_backend(1)", policy: Self.policy(level)) != .safe)
        guard case .typedConfirm(_, .dropAccount) = Self.level("DROP ROLE ann", policy: Self.policy(level)) else {
            Issue.record("a dropped account did not ask for its name")
            return
        }
    }

    @Test(arguments: [nil] + WriteConfirmation.allCases.map(Optional.some))
    func noLevelMakesProductionAskLess(level: WriteConfirmation?) {
        let changed = Self.policy(level, label: .production)
        let today = ProtectionPolicy(isProduction: true, softDeletionConfirms: true)
        for sql in ["INSERT INTO t VALUES (1)", "DROP TABLE t", "DELETE FROM t WHERE id = 1", "FROBNICATE", "SELECT 1"] {
            #expect(Self.level(sql, policy: changed) == Self.level(sql, policy: today))
        }
        #expect(Self.level("INSERT INTO t VALUES (1)", "SELECT 1", "TRUNCATE t", policy: changed)
            == .typedConfirm(objectName: "appdb", reason: .batchOnProduction(count: 2)))
    }

    @Test func aRunAsksOnceWithItsNumberAndPlace() async throws {
        let prompter = RecordingPrompter(.typeExpectedName)
        let statements = (1...500).map { "INSERT INTO t VALUES (\($0))" }
        let approval = try #require(await ProtectionGate.authorize(
            .sqlStatements(statements, target: Self.target), policy: Self.policy(.everyWrite), presenter: prompter
        ))
        let prompt = try #require(prompter.prompts.first)
        #expect(prompter.prompts.count == 1)
        #expect(prompt.level == .confirm(.batch(count: 500)))
        #expect(prompt.operations.count == 500)
        #expect(prompt.target == Self.target)
        for sql in statements {
            let covered = approval.covers(
                sql, sessionID: Self.target.sessionID, policy: Self.policy(.everyWrite), level: .confirm(.write)
            )
            #expect(covered)
        }
    }

    /// Where a level asks about deletions, a script that may hold one asks
    /// before it starts, and then not again.
    @Test(arguments: [
        (nil, nil, nil),
        (.never, nil, nil),
        (.destructive, .confirm(.script(name: "dump.sql")), nil),
        (.everyWrite, .confirm(.script(name: "dump.sql")), .confirm(.importRows(table: "people"))),
    ] as [(WriteConfirmation?, DangerLevel?, DangerLevel?)])
    func scriptsAndImports(level: WriteConfirmation?, script: DangerLevel?, rows: DangerLevel?) async throws {
        let policy = Self.policy(level, soft: true)
        let estimate = WriteEstimate.rowImport(RowImportEstimate(table: "people", rowCount: 5, tableContents: .holdsRows))
        for (estimate, expected) in [(nil, script), (estimate, rows)] as [(WriteEstimate?, DangerLevel?)] {
            let prompter = RecordingPrompter(.typeExpectedName)
            let request = WriteRequest.sqlStream(name: "dump.sql", byteCount: 1, estimate: estimate, target: Self.target)
            let approval = try #require(await ProtectionGate.authorize(request, policy: policy, presenter: prompter))
            #expect(prompter.prompts.map(\.level) == [expected].compactMap { $0 })
            let insert = ClassifiedOperation(effect: .dataWrite(.insert, hasTopLevelWhere: false), display: "")
            #expect(approval.covers(insert, sessionID: Self.target.sessionID, policy: policy))
            let wipe = ClassifiedOperation(effect: .dataWrite(.delete, hasTopLevelWhere: false), display: "")
            let coversWipe = approval.covers(wipe, sessionID: Self.target.sessionID, policy: policy)
            #expect(coversWipe == (level != nil))
        }
    }

    @Test func aClientToolAsksLikeAScript() async {
        let file = URL(filePath: "/dev/null")
        let run = ExternalToolRun(plan: ExternalToolPlan(executable: .psql, executableURL: file, fileURL: file), estimate: nil)
        func level(_ policy: ProtectionPolicy) -> DangerLevel { ProtectionGate.level(for: run, policy: policy, target: Self.target) }
        #expect(level(Self.policy(nil)) == .safe)
        #expect(level(Self.policy(.never)) == .safe)
        #expect(level(Self.policy(.destructive)) == .confirm(.externalTool(tool: "psql", destructive: false)))
        #expect(level(Self.policy(.everyWrite)) == .confirm(.externalTool(tool: "psql", destructive: false)))
    }

    @Test func withNobodyToAskAWriteIsRefusedWhereEveryWriteAsks() async {
        let write = WriteRequest.sqlStatements(["INSERT INTO t VALUES (1)"], target: Self.target)
        #expect(await ProtectionGate.authorize(write, policy: Self.policy(.everyWrite), presenter: nil) == nil)
        #expect(await ProtectionGate.authorize(write, policy: Self.policy(.destructive), presenter: nil) != nil)
    }

    @Test func anApprovalEndsWhenTheLevelGetsStricter() async throws {
        let sql = "INSERT INTO t VALUES (1)"
        let approval = try #require(await ProtectionGate.authorize(
            .sqlStatements([sql, sql], target: Self.target), policy: Self.policy(.never), presenter: nil
        ))
        func covers(_ policy: ProtectionPolicy) -> Bool {
            approval.covers(sql, sessionID: Self.target.sessionID, policy: policy, level: .confirm(.write))
        }
        #expect(covers(Self.policy(.never)))
        #expect(!covers(Self.policy(.everyWrite)))
        #expect(!covers(Self.policy(.never, label: .production)))
    }

    /// A card shows a statement somebody has to approve anyway, so it names
    /// the risk where the connection would not ask.
    @Test func aCardNamesTheRiskAtNever() {
        let protection = ConnectionProtection(confirmation: .never)
        #expect(Self.level("DROP TABLE t", policy: .namingRisks(of: protection)) == .confirm(.dropObject))
        #expect(Self.level("DROP TABLE t", policy: .namingRisks(of: ConnectionProtection(label: .production, confirmation: .never)))
            == .typedConfirm(objectName: "t", reason: .dropOnProduction))
    }
}
