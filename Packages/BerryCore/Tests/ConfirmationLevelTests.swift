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
                sql, operations: DangerGuard.classify(sql, driver: .postgres), sessionID: Self.target.sessionID,
                policy: Self.policy(.everyWrite)
            )
            #expect(covered)
        }
    }

    /// The sharper warning is not lost in the number.
    @Test(arguments: [
        ("DELETE FROM t", .deleteWithoutWhere), ("UPDATE t SET a = 1", .updateWithoutWhere),
        ("SELECT pg_terminate_backend(1)", .terminateSession), ("DROP TABLE t", .batch(count: 2)),
    ] as [(String, DangerReason)])
    func aRunNamesTheWorstOfItsStatements(sql: String, reason: DangerReason) {
        #expect(Self.level("INSERT INTO t VALUES (1)", sql, policy: Self.policy(.everyWrite)) == .confirm(reason))
    }

    /// Where a level asks about deletions, a script that may hold one asks
    /// before it starts, and then not again. An import nobody was asked about
    /// covers no DELETE without WHERE.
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
            #expect(coversWipe == (level == .never || expected != nil))
        }
    }

    /// An INSERT asks nothing by itself where only deletions are asked about.
    @Test(arguments: [
        (nil, .staging, nil), (.never, .staging, nil),
        (.destructive, .staging, .confirm(.batch(count: 3))),
        (.everyWrite, .staging, .confirm(.batch(count: 3))),
        (nil, .production, .typedConfirm(objectName: "appdb", reason: .batchOnProduction(count: 3))),
    ] as [(WriteConfirmation?, EnvironmentLabel, DangerLevel?)])
    func aRepeatedBatchThatWritesAsksOnceLikeAScript(
        level: WriteConfirmation?, label: EnvironmentLabel, expected: DangerLevel?
    ) async throws {
        let policy = Self.policy(level, label: label, soft: true)
        for write in ["INSERT INTO t VALUES (1)", "FROBNICATE t"] {
            let prompter = RecordingPrompter(.typeExpectedName)
            let approval = try #require(await ProtectionGate.authorize(
                .repeatedBatch([write, "SELECT 1", write, "SELECT 1", write, "SELECT 1"], counts: [3], target: Self.target),
                policy: policy, presenter: prompter
            ))
            #expect(prompter.prompts.map(\.level) == [expected].compactMap { $0 }, "\(write)")
            #expect(prompter.prompts.allSatisfy { $0.batchRepeats == [3] })
            let operations = DangerGuard.classify(write, driver: .postgres)
            for isCovered in [true, true, true, false] {
                let covers = approval.covers(write, operations: operations, sessionID: Self.target.sessionID, policy: policy)
                #expect(covers == isCovered, "\(write)")
            }
        }
    }

    @Test(arguments: [nil] + WriteConfirmation.allCases.map(Optional.some), [EnvironmentLabel.staging, .production])
    func aRepeatedBatchThatOnlyReadsAsksNothing(level: WriteConfirmation?, label: EnvironmentLabel) async {
        let prompter = RecordingPrompter(.typeExpectedName)
        let approval = await ProtectionGate.authorize(
            .repeatedBatch(["SELECT 1", "SELECT 1"], counts: [2], target: Self.target),
            policy: Self.policy(level, label: label, soft: true), presenter: prompter
        )
        #expect(approval != nil && prompter.prompts.isEmpty)
    }

    /// The INSERT runs once, beside a batch that reads twice.
    @Test func aWriteBesideARepeatedBatchIsNotRepeated() async {
        let prompter = RecordingPrompter(.typeExpectedName)
        let approval = await ProtectionGate.authorize(
            .repeatedBatch(["INSERT INTO t VALUES (1)", "SELECT 1", "SELECT 1"], counts: [2], target: Self.target),
            policy: Self.policy(.destructive), presenter: prompter
        )
        #expect(approval != nil && prompter.prompts.isEmpty)
    }

    /// What a statement of the batch asks by itself says more.
    @Test func aRepeatedDeletionIsAskedAboutAsOne() async throws {
        let prompter = RecordingPrompter(.typeExpectedName)
        _ = try #require(await ProtectionGate.authorize(
            .repeatedBatch(["DELETE FROM t", "DELETE FROM t"], counts: [2], target: Self.target),
            policy: Self.policy(.destructive), presenter: prompter
        ))
        #expect(prompter.prompts.map(\.level) == [.confirm(.deleteWithoutWhere)])
        #expect(prompter.prompts.first?.batchRepeats == [2])
    }

    /// Another program runs the script, which is asked about unless the
    /// person chose never to be asked and the whole file was read. The sheet
    /// for archives has only pg_restore, which asks like a script.
    @Test func aClientThatRunsAScriptIsAskedAbout() {
        let file = URL(filePath: "/dev/null")
        func level(_ tool: CLIExecutable, _ policy: ProtectionPolicy, read found: Set<WriteEffect>? = []) -> DangerLevel {
            let plan = ExternalToolPlan(executable: tool, executableURL: file, fileURL: file)
            let run = ExternalToolRun(plan: plan, estimate: nil, alwaysAsked: found)
            return ProtectionGate.level(for: run, policy: policy, target: Self.target)
        }
        for tool in [CLIExecutable.psql, .mysql, .sqlite3] {
            let asked = DangerLevel.confirm(.externalTool(tool: tool.binaryName, destructive: false))
            #expect(level(tool, Self.policy(nil)) == asked)
            #expect(level(tool, Self.policy(.never)) == .safe)
            #expect(level(tool, Self.policy(.never), read: nil) == asked)
            #expect(level(tool, Self.policy(.never), read: [.sessionControl]) == .confirm(.terminateSession))
            #expect(level(tool, Self.policy(.never), read: [.accountDrop])
                == .typedConfirm(objectName: "appdb", reason: .dropAccount))
            // Production and a connection that needs its owner stay strict.
            #expect(level(tool, Self.policy(.never, label: .production))
                == .typedConfirm(objectName: "appdb", reason: .externalToolOnProduction(tool: tool.binaryName, destructive: false)))
            let owned = ProtectionPolicy(ConnectionProtection(confirmation: .never, asksForOwner: true), softDeletionConfirms: false)
            #expect(level(tool, owned) == asked)
            #expect(level(tool, Self.policy(.destructive)) == asked)
            #expect(level(tool, Self.policy(.everyWrite)) == asked)
        }
        #expect(level(.pg_restore, Self.policy(nil)) == .safe)
        #expect(level(.pg_restore, Self.policy(.destructive)) == .confirm(.externalTool(tool: "pg_restore", destructive: false)))
    }

    // MARK: Order of the levels

    /// From the laxest to the strictest. The policies of one step ask alike.
    private static let steps: [[ProtectionPolicy]] = {
        let labels: [EnvironmentLabel?] = [nil, .development, .staging, .custom(name: "Customer", color: .teal)]
        func step(_ level: WriteConfirmation?, soft: [Bool]) -> [ProtectionPolicy] {
            labels.flatMap { label in soft.map { policy(level, label: label, soft: $0) } }
        }
        let levels = [nil] + WriteConfirmation.allCases.map(Optional.some)
        let production = levels.flatMap { level in [false, true].map { policy(level, label: .production, soft: $0) } }
        return [
            step(.never, soft: [false, true]), step(nil, soft: [false]), step(nil, soft: [true]),
            step(.destructive, soft: [false, true]), step(.everyWrite, soft: [false, true]), production,
        ]
    }()

    private static func cost(_ level: DangerLevel) -> Int {
        switch level {
        case .safe: 0
        case .confirm: 1
        case .typedConfirm: 2
        }
    }

    /// The most that is asked while a file with `operation` in it is brought
    /// in: before it starts, or when the statement's turn comes.
    private static func cost(ofFile estimate: WriteEstimate?, with operation: ClassifiedOperation, policy: ProtectionPolicy) async throws -> Int {
        let prompter = RecordingPrompter(.typeExpectedName)
        let approval = try #require(await ProtectionGate.authorize(
            .sqlStream(name: "dump.sql", byteCount: 1, estimate: estimate, target: target), policy: policy, presenter: prompter
        ))
        let before = prompter.prompts.map { cost($0.level) }.max() ?? 0
        if approval.covers(operation, sessionID: target.sessionID, policy: policy) { return before }
        return max(before, cost(ProtectionGate.level(for: [[operation]], policy: policy, target: target)))
    }

    /// Whatever a statement does and however it is brought in, a stricter
    /// step never asks for less than a laxer one.
    @Test(arguments: ProtectionBaselineTests.rows.map(\.effect))
    func aStricterLevelNeverAsksLess(effect: WriteEffect) async throws {
        let operation = ClassifiedOperation(effect: effect, display: "it", typedName: "thing")
        let others = ProtectionBaselineTests.rows.map { ClassifiedOperation(effect: $0.effect, display: "other", typedName: "other") }
        let file = URL(filePath: "/dev/null")
        let plan = ExternalToolPlan(executable: .psql, executableURL: file, fileURL: file)
        var script = ScriptEstimate()
        script.add([operation])
        let tools = [nil, WriteEstimate.script(script)].map { ExternalToolRun(plan: plan, estimate: $0) }
        let imports = [.empty, .holdsRows, .unknown].map { (contents: RowImportEstimate.TableContents) in
            WriteEstimate.rowImport(RowImportEstimate(table: "people", rowCount: 5, tableContents: contents))
        }

        func allCosts(_ policy: ProtectionPolicy) async throws -> [Int] {
            func asked(_ statements: [[ClassifiedOperation]]) -> Int {
                Self.cost(ProtectionGate.level(for: statements, policy: policy, target: Self.target))
            }
            var costs = [asked([[operation]])]
            costs += others.map { asked([[operation], [$0]]) }
            costs += others.map { asked([[operation, $0]]) }
            costs += tools.map { Self.cost(ProtectionGate.level(for: $0, policy: policy, target: Self.target)) }
            costs.append(try await Self.cost(ofFile: nil, with: operation, policy: policy))
            for estimate in imports { costs.append(try await Self.cost(ofFile: estimate, with: operation, policy: policy)) }
            return costs
        }

        var laxer: [Int] = []
        for step in Self.steps {
            let costs = try await allCosts(step[0])
            for policy in step.dropFirst() { #expect(try await allCosts(policy) == costs, "\(policy)") }
            #expect(zip(laxer, costs).allSatisfy { $0 <= $1 }, "\(step[0]): \(laxer) then \(costs)")
            laxer = costs
        }
    }

    /// The question before a file is about its rows and objects, not about
    /// what reaches beyond them.
    @Test(arguments: [WriteEffect.accountDrop, .sessionControl])
    func noFileCoversAnAccountDropOrTheEndOfASession(effect: WriteEffect) async throws {
        let operation = ClassifiedOperation(effect: effect, display: "it", typedName: "thing")
        let file = URL(filePath: "/dev/null")
        var script = ScriptEstimate()
        script.add([operation])
        let run = ExternalToolRun(
            plan: ExternalToolPlan(executable: .psql, executableURL: file, fileURL: file), estimate: .script(script)
        )
        for policy in Self.steps.joined() {
            let approval = try #require(await ProtectionGate.authorize(
                .sqlStream(name: "dump.sql", byteCount: 1, target: Self.target), policy: policy,
                presenter: RecordingPrompter(.typeExpectedName)
            ))
            #expect(!approval.covers(operation, sessionID: Self.target.sessionID, policy: policy))
            // A tool is asked about once, so its question has to be the one
            // the statement would ask by itself.
            guard !policy.isProduction else { continue }
            let expected: DangerLevel = effect == .accountDrop
                ? .typedConfirm(objectName: "appdb", reason: .dropAccount) : .confirm(.terminateSession)
            #expect(ProtectionGate.level(for: run, policy: policy, target: Self.target) == expected)
        }
    }

    /// What was approved under one step is not enough under a stricter one,
    /// and still enough under the same or, off production, a laxer one.
    @Test func anApprovalIsWorthTheStepItWasGivenUnder() {
        for (index, step) in Self.steps.enumerated() {
            for (otherIndex, other) in Self.steps.enumerated() {
                let sameEnvironment = step[0].environment == other[0].environment
                for current in step {
                    for earlier in other {
                        #expect(current.isMet(by: earlier) == (index <= otherIndex && sameEnvironment), "\(current) after \(earlier)")
                    }
                }
            }
        }
    }

    /// The app-wide warning is off and a script is running when a level is
    /// chosen that asks before deletions.
    @Test func theRestOfAScriptIsAskedAboutOnceALevelIsChosen() async throws {
        let approval = try #require(await ProtectionGate.authorize(
            .sqlStream(name: "dump.sql", byteCount: 1, target: Self.target), policy: Self.policy(nil), presenter: nil
        ))
        let delete = ClassifiedOperation(effect: .dataWrite(.delete, hasTopLevelWhere: true), display: "")
        #expect(approval.covers(delete, sessionID: Self.target.sessionID, policy: Self.policy(nil)))
        #expect(!approval.covers(delete, sessionID: Self.target.sessionID, policy: Self.policy(.destructive)))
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
            approval.covers(
                sql, operations: DangerGuard.classify(sql, driver: .postgres), sessionID: Self.target.sessionID, policy: policy
            )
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
