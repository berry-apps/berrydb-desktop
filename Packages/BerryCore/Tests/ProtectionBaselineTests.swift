import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// What a connection marked as production, and one without a label, are
/// asked for each kind of operation, written out in full. A connection whose
/// protection nobody changed must keep every answer below, so a change of a
/// value here is a change of what existing connections confirm.
@Suite("Confirmations of existing connections")
struct ProtectionBaselineTests {
    private static let target = WriteTarget(
        sessionID: UUID(), connectionName: "Orders", databaseName: "appdb", driver: .postgres
    )
    private static let production = ProtectionPolicy(isProduction: true, softDeletionConfirms: true)
    private static let unlabelled = ProtectionPolicy(isProduction: false, softDeletionConfirms: true)
    /// The app's warning before deletions is switched off.
    private static let quiet = ProtectionPolicy(isProduction: false, softDeletionConfirms: false)

    struct Row: Sendable, CustomTestStringConvertible {
        let effect: WriteEffect
        /// The reason asked with, and whether a name is typed.
        let onProduction: (reason: DangerReason, typed: Bool)?
        let unlabelled: (reason: DangerReason, typed: Bool)?
        let quiet: (reason: DangerReason, typed: Bool)?

        var testDescription: String { "\(effect)" }

        init(
            _ effect: WriteEffect, _ onProduction: (DangerReason, Bool)?,
            _ unlabelled: (DangerReason, Bool)?, _ quiet: (DangerReason, Bool)?
        ) {
            self.effect = effect
            self.onProduction = onProduction.map { (reason: $0.0, typed: $0.1) }
            self.unlabelled = unlabelled.map { (reason: $0.0, typed: $0.1) }
            self.quiet = quiet.map { (reason: $0.0, typed: $0.1) }
        }
    }

    private static let write: (DangerReason, Bool) = (.writeOnProduction, false)

    static let rows: [Row] = [
        Row(.read, nil, nil, nil),
        Row(.statistics, nil, nil, nil),
        Row(.transactionControl, nil, nil, nil),
        Row(.sessionState, nil, nil, nil),
        Row(.lockingRead, write, nil, nil),
        Row(.dataWrite(.insert, hasTopLevelWhere: false), write, nil, nil),
        Row(.dataWrite(.insert, hasTopLevelWhere: true), write, nil, nil),
        Row(.dataWrite(.merge, hasTopLevelWhere: false), write, nil, nil),
        Row(.dataWrite(.replace, hasTopLevelWhere: false), write, nil, nil),
        Row(.dataWrite(.update, hasTopLevelWhere: true), write, nil, nil),
        Row(
            .dataWrite(.update, hasTopLevelWhere: false),
            (.updateWithoutWhere, false), (.updateWithoutWhere, false), (.updateWithoutWhere, false)
        ),
        Row(.dataWrite(.delete, hasTopLevelWhere: true), write, (.deleteData, false), nil),
        Row(
            .dataWrite(.delete, hasTopLevelWhere: false),
            (.deleteWithoutWhere, false), (.deleteWithoutWhere, false), (.deleteWithoutWhere, false)
        ),
        Row(.schemaChange, write, nil, nil),
        Row(.schemaDrop(.drop), (.dropOnProduction, true), (.dropObject, false), nil),
        Row(.schemaDrop(.truncate), (.truncateOnProduction, true), (.truncateTable, false), nil),
        Row(.dataLossDDL, (.dropColumn, true), (.dropColumn, false), nil),
        Row(.privilege, write, nil, nil),
        Row(.accountDrop, (.dropAccount, true), (.dropAccount, true), (.dropAccount, true)),
        Row(.sessionControl, (.terminateSession, true), (.terminateSession, false), (.terminateSession, false)),
        Row(.serverSideEffect, write, nil, nil),
        Row(.serverWide(.stop), (.stopServer, true), (.stopServer, false), (.stopServer, false)),
        Row(.serverWide(.swapDatabases), (.swapDatabases, false), (.swapDatabases, false), (.swapDatabases, false)),
        Row(.procedural, write, nil, nil),
        Row(.unknown, (.unrecognizedOnProduction, false), nil, nil),
    ]

    private static func level(_ ask: (reason: DangerReason, typed: Bool)?, name: String) -> DangerLevel {
        guard let ask else { return .safe }
        return ask.typed ? .typedConfirm(objectName: name, reason: ask.reason) : .confirm(ask.reason)
    }

    private static func levels(asked request: WriteRequest, policy: ProtectionPolicy) async -> [DangerLevel] {
        let prompter = RecordingPrompter(.typeExpectedName)
        #expect(await ProtectionGate.authorize(request, policy: policy, presenter: prompter) != nil)
        return prompter.prompts.map(\.level)
    }

    @Test(arguments: rows)
    func oneOperation(row: Row) async {
        let operation = ClassifiedOperation(effect: row.effect, display: "it", typedName: "thing")
        let cases = [(Self.production, row.onProduction), (Self.unlabelled, row.unlabelled), (Self.quiet, row.quiet)]
        for (policy, ask) in cases {
            let expected = Self.level(ask, name: "thing")
            #expect(ProtectionGate.level(for: [[operation]], policy: policy, target: Self.target) == expected)
            let request = WriteRequest.classified([operation], target: Self.target)
            #expect(await Self.levels(asked: request, policy: policy) == (expected == .safe ? [] : [expected]))
            #expect(await ProtectionGate.authorize(request, policy: policy, presenter: RecordingPrompter(.decline)) == nil
                || expected == .safe)
            // With nothing to ask through, production refuses and any other
            // connection runs it.
            let unasked = await ProtectionGate.authorize(request, policy: policy, presenter: nil)
            #expect((unasked != nil) == (expected == .safe || policy != Self.production))
        }
    }

    /// On production several of them cost the database's name once. Elsewhere
    /// they ask what the worst of them asks.
    @Test(arguments: rows)
    func twoOperations(row: Row) {
        let operation = ClassifiedOperation(effect: row.effect, display: "it", typedName: "thing")
        func level(_ policy: ProtectionPolicy) -> DangerLevel {
            ProtectionGate.level(for: [[operation], [operation]], policy: policy, target: Self.target)
        }
        #expect(level(Self.production) == (row.onProduction == nil
            ? .safe : .typedConfirm(objectName: "appdb", reason: .batchOnProduction(count: 2))))
        for (policy, ask) in [(Self.unlabelled, row.unlabelled), (Self.quiet, row.quiet)] {
            guard let ask else {
                #expect(level(policy) == .safe)
                continue
            }
            let expected = ask.reason.isSoftDataDeletion
                ? DangerLevel.confirm(.deleteBatch(count: 2)) : Self.level(ask, name: "appdb")
            #expect(level(policy) == expected)
        }
    }

    @Test func scriptsAndImports() async {
        func rows(_ contents: RowImportEstimate.TableContents) -> WriteEstimate {
            .rowImport(RowImportEstimate(table: "people", rowCount: 5, tableContents: contents))
        }
        let byName = DangerLevel.typedConfirm(objectName: "appdb", reason: .importOnProduction(table: "people"))
        let cases: [(WriteEstimate?, DangerLevel)] = [
            (nil, .typedConfirm(objectName: "appdb", reason: .scriptOnProduction(name: "dump.sql"))),
            (rows(.empty), .confirm(.importOnProduction(table: "people"))),
            (rows(.holdsRows), byName),
            (rows(.unknown), byName),
        ]
        for (estimate, expected) in cases {
            let request = WriteRequest.sqlStream(name: "dump.sql", byteCount: 1, estimate: estimate, target: Self.target)
            #expect(await Self.levels(asked: request, policy: Self.production) == [expected])
            #expect(await ProtectionGate.authorize(request, policy: Self.production, presenter: nil) == nil)
            #expect(await Self.levels(asked: request, policy: Self.unlabelled) == [])
        }
    }

    /// Off production a script's statements meet the rules one by one: its
    /// approval stands in for the soft deletion confirms and for no other.
    /// On production it stands in for all but ending a session, stopping the
    /// server and dropping an account.
    @Test(arguments: rows)
    func aScriptsApprovalCovers(row: Row) async throws {
        let operation = ClassifiedOperation(effect: row.effect, display: "it", typedName: "thing")
        let stream = WriteRequest.sqlStream(name: "dump.sql", byteCount: nil, target: Self.target)
        for (policy, ask) in [(Self.production, row.onProduction), (Self.unlabelled, row.unlabelled)] {
            let approval = try #require(await ProtectionGate.authorize(
                stream, policy: policy, presenter: RecordingPrompter(.typeExpectedName)
            ))
            let asksAlone = [.accountDrop, .sessionControl, .serverWide(.stop)].contains(row.effect)
            let expected = policy == Self.production
                ? !asksAlone : ask == nil || ask?.reason.isSoftDataDeletion == true
            #expect(approval.covers(operation, sessionID: Self.target.sessionID, policy: policy) == expected)
            approval.finish()
            #expect(!approval.covers(operation, sessionID: Self.target.sessionID, policy: policy))
        }
    }

    @Test func accounts() async {
        let statements = ["CREATE ROLE reporting", "GRANT SELECT ON orders TO reporting"]
        func request(_ highPrivileges: [String]) -> WriteRequest {
            .accountCreation(statements, highPrivileges: highPrivileges, target: Self.target)
        }
        let batch = DangerLevel.typedConfirm(objectName: "appdb", reason: .batchOnProduction(count: 2))
        let high = DangerLevel.typedConfirm(objectName: "appdb", reason: .highPrivilegeGrant(["SUPERUSER"]))
        #expect(await Self.levels(asked: request([]), policy: Self.production) == [batch])
        #expect(await Self.levels(asked: request(["SUPERUSER"]), policy: Self.production) == [high])
        #expect(await Self.levels(asked: request(["SUPERUSER"]), policy: Self.unlabelled) == [])
    }

    @Test func clientTools() async {
        var wipes = ScriptEstimate()
        wipes.add(DangerGuard.classify("DELETE FROM orders", driver: .postgres))
        var drops = ScriptEstimate()
        drops.add(DangerGuard.classify("DROP TABLE orders", driver: .postgres))
        func request(_ estimate: ScriptEstimate?) -> WriteRequest {
            let file = URL(filePath: "/dev/null")
            let plan = ExternalToolPlan(executable: .psql, executableURL: file, fileURL: file)
            return .externalTool(ExternalToolRun(plan: plan, estimate: estimate.map(WriteEstimate.script)), target: Self.target)
        }
        func onProduction(destructive: Bool) -> DangerLevel {
            .typedConfirm(objectName: "appdb", reason: .externalToolOnProduction(tool: "psql", destructive: destructive))
        }
        #expect(await Self.levels(asked: request(nil), policy: Self.production) == [onProduction(destructive: false)])
        #expect(await Self.levels(asked: request(wipes), policy: Self.production) == [onProduction(destructive: true)])
        func offProduction(destructive: Bool) -> DangerLevel { .confirm(.externalTool(tool: "psql", destructive: destructive)) }
        #expect(await Self.levels(asked: request(nil), policy: Self.unlabelled) == [offProduction(destructive: false)])
        #expect(await Self.levels(asked: request(drops), policy: Self.unlabelled) == [offProduction(destructive: true)])
        #expect(await Self.levels(asked: request(wipes), policy: Self.unlabelled) == [.confirm(.deleteWithoutWhere)])
    }

    @Test func endingASession() async {
        let session = SessionSnapshot(
            key: .init(id: ServerSessionID(41), start: nil), user: "alice", database: "shop", state: .active,
            rawState: "active", query: ""
        )
        func asked(_ policy: ProtectionPolicy) async -> [DangerLevel] {
            let prompter = RecordingPrompter(.typeExpectedName)
            #expect(await ProtectionGate.authorize(
                .endSession, on: session, sql: "SELECT pg_terminate_backend(41)", policy: policy,
                target: Self.target, presenter: prompter
            ) != nil)
            return prompter.prompts.map(\.level)
        }
        #expect(await asked(Self.production) == [.typedConfirm(objectName: "41", reason: .terminateSession)])
        #expect(await asked(Self.unlabelled) == [.confirm(.terminateSession)])
        #expect(await asked(Self.quiet) == [.confirm(.terminateSession)])
        for policy in [Self.production, Self.unlabelled, Self.quiet] {
            #expect(await ProtectionGate.authorize(
                .endSession, on: session, sql: "SELECT pg_terminate_backend(41)", policy: policy,
                target: Self.target, presenter: nil
            ) == nil)
        }
    }
}
