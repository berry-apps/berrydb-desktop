import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// Records every prompt and answers it the same way. Passed to the gate
/// directly, so no process-wide state is involved.
final class RecordingPrompter: WritePrompter, @unchecked Sendable {
    enum Behaviour {
        case typeExpectedName
        case type(String?)
        case decline
    }

    private let lock = NSLock()
    private var recorded: [WritePrompt] = []
    let behaviour: Behaviour

    init(_ behaviour: Behaviour) {
        self.behaviour = behaviour
    }

    var prompts: [WritePrompt] { lock.withLock { recorded } }

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        lock.withLock { recorded.append(prompt) }
        switch behaviour {
        case .typeExpectedName: return .approved(typed: prompt.expectedTypedName)
        case .type(let text): return .approved(typed: text)
        case .decline: return .declined
        }
    }
}

@Suite("ProtectionGate")
struct ProtectionGateTests {
    private let target = WriteTarget(sessionID: UUID(), connectionName: "Orders", databaseName: "appdb", driver: .postgres)
    private let production = ProtectionPolicy(isProduction: true, softDeletionConfirms: true)
    private let unlabelled = ProtectionPolicy(isProduction: false, softDeletionConfirms: true)

    private func covers(_ authorization: WriteAuthorization, _ sql: String, session: UUID? = nil) -> Bool {
        let operations = DangerGuard.classify(sql, driver: target.driver)
        return authorization.covers(sql, operations: operations, sessionID: session ?? target.sessionID, policy: authorization.policy)
    }

    @Test func batchOnProductionAsksOnceWithDatabaseName() async {
        let inserts = (1...1_000).map { "INSERT INTO t VALUES (\($0))" }
        let prompter = RecordingPrompter(.typeExpectedName)

        let authorization = await ProtectionGate.authorize(
            .sqlStatements(inserts, target: target), policy: production, presenter: prompter
        )

        #expect(authorization != nil)
        #expect(prompter.prompts.count == 1)
        #expect(prompter.prompts.first?.level == .typedConfirm(objectName: "appdb", reason: .batchOnProduction(count: 1_000)))
        #expect(prompter.prompts.first?.operations.count == 1_000)

        let script = RecordingPrompter(.typeExpectedName)
        let streamed = await ProtectionGate.authorize(
            .sqlStream(name: "dump.sql", byteCount: 2_048, target: target), policy: production, presenter: script
        )
        #expect(streamed != nil)
        #expect(script.prompts.map(\.level) == [.typedConfirm(objectName: "appdb", reason: .scriptOnProduction(name: "dump.sql"))])
    }

    @Test func authorizationCoversOnlyApprovedStatements() async throws {
        let approved = "DELETE FROM t WHERE id = 1"
        let authorization = try #require(await ProtectionGate.authorize(
            .sqlStatements([approved], target: target), policy: production, presenter: RecordingPrompter(.typeExpectedName)
        ))

        #expect(!covers(authorization, "DROP TABLE t"))
        #expect(!covers(authorization, "DELETE FROM t"))
        #expect(covers(authorization, approved))
    }

    @Test func statementScopeIsConsumedOnUse() async throws {
        let insert = "INSERT INTO t VALUES (1)"
        let authorization = try #require(await ProtectionGate.authorize(
            .sqlStatements([insert, insert], target: target), policy: production, presenter: RecordingPrompter(.typeExpectedName)
        ))

        #expect(covers(authorization, insert))
        #expect(covers(authorization, insert))
        #expect(!covers(authorization, insert), "each approved statement runs as many times as it was approved")
    }

    @Test func authorizationIsBoundToSession() async throws {
        let insert = "INSERT INTO t VALUES (1)"
        let authorization = try #require(await ProtectionGate.authorize(
            .sqlStatements([insert], target: target), policy: production, presenter: RecordingPrompter(.typeExpectedName)
        ))

        #expect(!covers(authorization, insert, session: UUID()))
        #expect(covers(authorization, insert))
    }

    @Test func streamTokenExpiresOnFinish() async throws {
        let authorization = try #require(await ProtectionGate.authorize(
            .sqlStream(name: "dump.sql", byteCount: nil, target: target), policy: production,
            presenter: RecordingPrompter(.typeExpectedName)
        ))

        #expect(covers(authorization, "INSERT INTO t VALUES (1)"))
        #expect(covers(authorization, "DROP TABLE t"))
        authorization.finish()
        #expect(!covers(authorization, "INSERT INTO t VALUES (2)"))
    }

    /// Off production a script covers only what the soft deletion switch
    /// could lower, as a run of the file always did.
    @Test func scriptOffProductionStillAsksForUpdateWithoutWhere() async throws {
        let silent = RecordingPrompter(.decline)
        let authorization = try #require(await ProtectionGate.authorize(
            .sqlStream(name: "dump.sql", byteCount: nil, target: target), policy: unlabelled, presenter: silent
        ))

        #expect(silent.prompts.isEmpty)
        #expect(covers(authorization, "DELETE FROM t WHERE id = 1"))
        #expect(!covers(authorization, "UPDATE t SET a = 1"))
    }

    @Test func nilPrompterRefusesOnProduction() async {
        let delete = WriteRequest.sqlStatements(["DELETE FROM t WHERE id = 1"], target: target)

        #expect(await ProtectionGate.authorize(delete, policy: production, presenter: nil) == nil)
        #expect(await ProtectionGate.authorize(delete, policy: unlabelled, presenter: nil) != nil)
        // A read needs no prompter anywhere.
        let read = WriteRequest.sqlStatements(["SELECT 1"], target: target)
        #expect(await ProtectionGate.authorize(read, policy: production, presenter: nil) != nil)
    }

    @Test func presenterCannotApproveWrongTypedName() async {
        let drop = WriteRequest.sqlStatements(["DROP TABLE orders"], target: target)

        #expect(await ProtectionGate.authorize(drop, policy: production, presenter: RecordingPrompter(.type("order"))) == nil)
        #expect(await ProtectionGate.authorize(drop, policy: production, presenter: RecordingPrompter(.type(nil))) == nil)
        #expect(await ProtectionGate.authorize(drop, policy: production, presenter: RecordingPrompter(.decline)) == nil)
        #expect(await ProtectionGate.authorize(drop, policy: production, presenter: RecordingPrompter(.type("orders"))) != nil)
    }

    @Test func emptyTypedNameIsRefusedWithoutPrompting() async {
        let nameless = WriteTarget(sessionID: UUID(), connectionName: "", databaseName: "", driver: .postgres)
        let prompter = RecordingPrompter(.typeExpectedName)

        let authorization = await ProtectionGate.authorize(
            .sqlStatements(["DROP TABLE a, b"], target: nameless), policy: production, presenter: prompter
        )

        #expect(authorization == nil)
        #expect(prompter.prompts.isEmpty)
    }

    @Test func classifiedNoSQLOperationsUseSamePolicy() async {
        let drop = ClassifiedOperation(effect: .schemaDrop(.drop), display: "db.orders.drop()", typedName: "orders")
        let onProduction = RecordingPrompter(.typeExpectedName)
        let offProduction = RecordingPrompter(.typeExpectedName)

        #expect(await ProtectionGate.authorize(.classified([drop], target: target), policy: production, presenter: onProduction) != nil)
        #expect(await ProtectionGate.authorize(.classified([drop], target: target), policy: unlabelled, presenter: offProduction) != nil)

        #expect(onProduction.prompts.map(\.level) == [.typedConfirm(objectName: "orders", reason: .dropOnProduction)])
        #expect(offProduction.prompts.map(\.level) == [.confirm(.dropObject)])
        #expect(DangerGuard.classify("DROP TABLE orders", isProduction: true, driver: .postgres, target: target)
            == onProduction.prompts.first?.level)
    }

    @Test func noSQLInsertOnProductionConfirms() async {
        let insert = ClassifiedOperation(
            effect: .dataWrite(.insert, hasTopLevelWhere: true), display: #"db.orders.insertOne({"total":1})"#
        )
        let onProduction = RecordingPrompter(.typeExpectedName)
        let offProduction = RecordingPrompter(.decline)

        #expect(await ProtectionGate.authorize(.classified([insert], target: target), policy: production, presenter: onProduction) != nil)
        #expect(await ProtectionGate.authorize(.classified([insert], target: target), policy: unlabelled, presenter: offProduction) != nil)

        #expect(onProduction.prompts.map(\.level) == [.confirm(.writeOnProduction)])
        #expect(offProduction.prompts.isEmpty, "an insert asks nothing off production")
        #expect(await ProtectionGate.authorize(.classified([insert], target: target), policy: production, presenter: nil) == nil)
        #expect(await ProtectionGate.authorize(
            .classified([insert], target: target), policy: production, presenter: RecordingPrompter(.decline)
        ) == nil)
    }

    /// Dropping an account is typed on every connection, and the soft
    /// deletion switch does not lower it.
    @Test func noSQLDropUserAlwaysTypedConfirm() async {
        let drop = ClassifiedOperation(effect: .accountDrop, display: #"db.dropUser("reporting")"#, typedName: "reporting")
        let request = WriteRequest.classified([drop], target: target)
        let quiet = ProtectionPolicy(isProduction: false, softDeletionConfirms: false)

        for policy in [production, unlabelled, quiet] {
            let prompter = RecordingPrompter(.typeExpectedName)
            #expect(await ProtectionGate.authorize(request, policy: policy, presenter: prompter) != nil)
            #expect(prompter.prompts.map(\.level) == [.typedConfirm(objectName: "reporting", reason: .dropAccount)])
            #expect(await ProtectionGate.authorize(request, policy: policy, presenter: RecordingPrompter(.type("report"))) == nil)
            #expect(await ProtectionGate.authorize(request, policy: policy, presenter: RecordingPrompter(.type(nil))) == nil)
        }
    }

    @Test func classifiedAuthorizationCoversOnlyApprovedOperations() async throws {
        let insert = ClassifiedOperation(effect: .dataWrite(.insert, hasTopLevelWhere: true), display: "SET greeting hello")
        let other = ClassifiedOperation(effect: .dataWrite(.insert, hasTopLevelWhere: true), display: "SET greeting bye")
        let authorization = try #require(await ProtectionGate.authorize(
            .classified([insert, insert], target: target), policy: production, presenter: RecordingPrompter(.typeExpectedName)
        ))

        #expect(!authorization.covers(other, sessionID: target.sessionID, policy: production))
        #expect(!authorization.covers(insert, sessionID: UUID(), policy: production))
        #expect(!authorization.covers(insert, sessionID: target.sessionID, policy: unlabelled))
        #expect(authorization.covers(insert, sessionID: target.sessionID, policy: production))
        #expect(authorization.covers(insert, sessionID: target.sessionID, policy: production))
        #expect(!authorization.covers(insert, sessionID: target.sessionID, policy: production), "each approved operation runs once")
    }

    /// A bundle approved as a whole covers its operations until it
    /// finishes. Off production nothing was asked for it, so it does not
    /// cover an operation that needs more than a soft deletion confirm.
    @Test func scriptAuthorizationCoversClassifiedOperationsUntilFinished() async throws {
        let insert = ClassifiedOperation(effect: .dataWrite(.insert, hasTopLevelWhere: true), display: "insert")
        let wipe = ClassifiedOperation(effect: .dataWrite(.delete, hasTopLevelWhere: false), display: "wipe")
        let dropUser = ClassifiedOperation(effect: .accountDrop, display: "drop user", typedName: "reporting")

        let onProduction = try #require(await ProtectionGate.authorize(
            .sqlStream(name: "bundle", byteCount: nil, target: target), policy: production,
            presenter: RecordingPrompter(.typeExpectedName)
        ))
        #expect(onProduction.covers(insert, sessionID: target.sessionID, policy: production))
        #expect(onProduction.covers(wipe, sessionID: target.sessionID, policy: production))
        onProduction.finish()
        #expect(!onProduction.covers(insert, sessionID: target.sessionID, policy: production))

        let offProduction = try #require(await ProtectionGate.authorize(
            .sqlStream(name: "bundle", byteCount: nil, target: target), policy: unlabelled, presenter: nil
        ))
        #expect(offProduction.covers(insert, sessionID: target.sessionID, policy: unlabelled))
        #expect(!offProduction.covers(wipe, sessionID: target.sessionID, policy: unlabelled))
        #expect(!offProduction.covers(dropUser, sessionID: target.sessionID, policy: unlabelled))
    }

    private static let everyProtection: [ConnectionProtection] = {
        let levels: [WriteConfirmation?] = [nil] + WriteConfirmation.allCases.map(Optional.some)
        let labels: [EnvironmentLabel?] = [nil, .production]
        return labels.flatMap { label in levels.map { ConnectionProtection(label: label, confirmation: $0) } }
    }()

    /// No label, level or switch turns these off.
    @Test(arguments: everyProtection, [true, false])
    func emptyingADatabaseAndClearingARecordAlwaysAsk(_ protection: ConnectionProtection, _ softDeletionConfirms: Bool) async throws {
        let policy = ProtectionPolicy(protection, softDeletionConfirms: softDeletionConfirms)
        let target = WriteTarget(sessionID: UUID(), connectionName: "cache", databaseName: nil, driver: nil)
        let flush = ClassifiedOperation(effect: .schemaDrop(.database), display: "FLUSHDB")
        let flushAll = ClassifiedOperation(effect: .schemaDrop(.server), display: "FLUSHALL")
        let reset = ClassifiedOperation(effect: .schemaDrop(.records), display: "SLOWLOG RESET")
        #expect(ProtectionGate.level(for: [[flush]], policy: policy, target: target)
            == .typedConfirm(objectName: "cache", reason: .emptyDatabase))
        let all = DangerLevel.typedConfirm(objectName: "cache", reason: .emptyServer)
        #expect(ProtectionGate.level(for: [[flushAll]], policy: policy, target: target) == all)
        // One question for both says the worse of the two.
        if !policy.isProduction {
            #expect(ProtectionGate.level(for: [[flush], [flushAll]], policy: policy, target: target) == all)
        }
        #expect(ProtectionGate.level(for: [[reset]], policy: policy, target: target) == .confirm(.clearRecords))
        for operation in [flush, flushAll] {
            #expect(await ProtectionGate.authorize(.classified([operation], target: target), policy: policy, presenter: nil) == nil)
        }
        // Nor does the approval of a file.
        let file = try #require(await ProtectionGate.authorize(
            .sqlStream(name: "bundle", byteCount: nil, target: target), policy: policy, presenter: RecordingPrompter(.typeExpectedName)
        ))
        #expect(!file.covers(flush, sessionID: target.sessionID, policy: policy))
        #expect(!file.covers(flushAll, sessionID: target.sessionID, policy: policy))
    }

    /// The level that asks least still asks before nobody can work any more.
    @Test func stoppingTheServerAsksAtEveryLevel() {
        let target = WriteTarget(sessionID: UUID(), connectionName: "cache", databaseName: nil, driver: nil)
        let stop = ClassifiedOperation(effect: .serverWide(.stop), display: "SHUTDOWN")
        for protection in Self.everyProtection {
            let policy = ProtectionPolicy(protection, softDeletionConfirms: false)
            #expect(ProtectionGate.level(for: [[stop]], policy: policy, target: target) != .safe)
        }
    }

    /// Read-only mode refuses them without a question.
    @Test func readOnlyModeDoesNotAskAboutThem() async {
        let policy = ProtectionPolicy(ConnectionProtection(confirmation: .never, isReadOnly: true), softDeletionConfirms: true)
        let target = WriteTarget(sessionID: UUID(), connectionName: "cache", databaseName: nil, driver: nil)
        for effect in [WriteEffect.schemaDrop(.database), .schemaDrop(.server), .schemaDrop(.records)] {
            let prompter = RecordingPrompter(.typeExpectedName)
            let request = WriteRequest.classified([ClassifiedOperation(effect: effect, display: "it")], target: target)
            #expect(await ProtectionGate.authorize(request, policy: policy, presenter: prompter) == nil)
            #expect(prompter.prompts.isEmpty)
        }
    }
}
