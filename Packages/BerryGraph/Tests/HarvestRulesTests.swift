import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

/// The scripted catalog of the harvest tests with rules beside it.
private final class RulesIntrospector: TableRulesReading, @unchecked Sendable {
    let catalog = ScriptedIntrospector()
    private let lock = NSLock()
    private var stored: [TableRef: TableRules] = [:]
    var rules: [TableRef: TableRules] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    var failure: (any Error)?
    /// Closed, it keeps a pass at its first read of rules.
    let gate = Gate()

    func databases() async throws -> [DatabaseInfo] { [] }
    func objects(in database: String?) async throws -> [SchemaObject] { [] }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { try await catalog.tableDetail(ref) }
    func tableStats(_ ref: TableRef) async throws -> TableStats { try await catalog.tableStats(ref) }
    func ddl(of object: SchemaObject) async throws -> String { "" }
    func schemaVersionToken(scope: SchemaScope) async throws -> String? { try await catalog.schemaVersionToken(scope: scope) }
    func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] { try await catalog.objectSummaries(scope: scope) }
    func foreignKeys(scope: SchemaScope) async throws -> [ForeignKeyRelation] { try await catalog.foreignKeys(scope: scope) }
    func tableDetails(_ refs: [TableRef]) async throws -> [TableDetail] { try await catalog.tableDetails(refs) }
    var bulkIntrospection: Bool { true }
    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] { [] }

    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        catalog.record("rules", refs.count)
        await gate.wait()
        try Task.checkCancellation()
        if let failure {
            catalog.record("refused rules")
            throw failure
        }
        let known = rules
        return Dictionary(uniqueKeysWithValues: refs.map { ($0, known[$0] ?? TableRules()) })
    }

    var ruleReads: [Int] { catalog.calls.filter { $0.name == "rules" }.map(\.count) }
}

/// Counts the calls of `onRulesRead`.
private actor Landings {
    private(set) var count = 0
    func add() { count += 1 }
}

@Suite("Harvest of rules")
struct HarvestRulesTests {
    private let profile = UUID()
    private let checked = TableRules(constraints: [.init(name: "positive", kind: .check, definition: "id > 0")])
    private let first = TableRef(database: "shop", name: "t0")

    private func make(
        _ introspector: RulesIntrospector, chunk: Int = 500
    ) throws -> (store: BerryStore, coordinator: HarvestCoordinator, landings: Landings) {
        let store = try BerryStore(path: ":memory:")
        let landings = Landings()
        let coordinator = HarvestCoordinator(
            store: store, introspector: { _ in introspector }, onRulesRead: { _ in await landings.add() }, chunkSize: chunk
        )
        return (store, coordinator, landings)
    }

    /// The gate stays closed until the outcome is there, so waiting for the
    /// rules would never end.
    @Test func whoeverWaitsForTheSchemaDoesNotWaitForTheRules() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 5)
        fake.rules = [first: checked]
        let (store, coordinator, landings) = try make(fake, chunk: 2)
        guard case .updated = await coordinator.request(.userAction, for: profile) else { Issue.record("no pass"); return }
        let reader = GraphReader(store: store)
        #expect(try store.schemaGraphState(profileID: profile)?.detailedCount == 5)
        #expect(try reader.rules(profileID: profile, of: first) == nil)
        await fake.gate.open()
        try await waitUntil { await landings.count == 1 }
        #expect(try reader.rules(profileID: profile, of: first) == checked)
        #expect(fake.ruleReads == [2, 2, 1])
        #expect(try reader.rules(profileID: profile).count == 5)
    }

    /// The fingerprint of a table does not see its checks.
    @Test func aChangedCheckIsReadAndIsNoChangeOfTheSchema() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }
        fake.rules = [first: checked]
        guard case .unchanged = await coordinator.request(.ownDDL, for: profile) else { Issue.record("a change"); return }
        try await waitUntil { await landings.count == 2 }
        #expect(try GraphReader(store: store).rules(profileID: profile, of: first) == checked)
        #expect(try store.schemaChangeMarks(profileID: profile).count == 1)
    }

    /// A store of an earlier version has objects and no rules.
    @Test func anUnchangedCatalogStillReadsRulesThatAreMissing() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 3)
        fake.catalog.token = "v1"
        fake.failure = DriverError.queryFailed(message: "no right", code: 42501)
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        guard case .updated = await coordinator.request(.userAction, for: profile) else { Issue.record("no pass"); return }
        // The next request would cancel the read before it is refused.
        try await waitUntil { fake.catalog.calls.contains { $0.name == "refused rules" } }
        fake.failure = nil
        guard case .unchanged = await coordinator.request(.ownDDL, for: profile) else { Issue.record("a change"); return }
        try await waitUntil { await landings.count == 1 }
        #expect(try GraphReader(store: store).rules(profileID: profile).count == 3)
        // Refused rules are no failed pass.
        #expect(try store.schemaGraphState(profileID: profile)?.lastErrorCode == nil)
        _ = await coordinator.request(.ownDDL, for: profile)
        _ = await coordinator.request(.ownDDL, for: profile)
        #expect(fake.ruleReads == [3, 3])
    }

    @Test func aNewRequestDoesNotWaitForTheRulesOfThePassBefore() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 4)
        let (store, coordinator, landings) = try make(fake, chunk: 1)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { !fake.ruleReads.isEmpty }
        let next = Task { await coordinator.request(.ownDDL, for: profile) }
        try await waitUntil { await coordinator.waitingCount == 1 }
        await fake.gate.open()
        guard case .unchanged = await next.value else { Issue.record("no second pass"); return }
        try await waitUntil { await landings.count == 1 }
        // One read of the pass that was stopped, then all of the next.
        #expect(fake.ruleReads.count == 5)
        #expect(try GraphReader(store: store).rules(profileID: profile).count == 4)
    }

    @Test func leavingTheConnectionStopsTheRead() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 4)
        let (store, coordinator, landings) = try make(fake, chunk: 1)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { !fake.ruleReads.isEmpty }
        await coordinator.cancel(profileID: profile)
        await fake.gate.open()
        // The next pass starts only when this one is over.
        _ = await coordinator.request(.ownDDL, for: profile)
        try await waitUntil { await landings.count == 1 }
        #expect(fake.ruleReads.count == 5)
        #expect(try store.schemaGraphState(profileID: profile)?.lastErrorCode == nil)
    }

    // MARK: - What readers get

    @Test func theFullListingHasTheRulesAndSaysWhenTheyAreNotRead() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }
        let text = SchemaRulesRecord(database: "shop", name: "t0", kind: "table", rules: try checked.json())
        let damaged = SchemaRulesRecord(database: "shop", name: "t1", kind: "table", rules: "?")
        try store.applySchemaRules(profileID: profile, rules: [text, damaged], scope: nil)
        let service = BerryGraphQueryService(reader: GraphReader(store: store))
        func list(
            _ detail: BerryGraphQueryService.SchemaDetail, bytes: Int, rules: Bool = true
        ) throws -> [BerryGraphQueryService.SchemaObject] {
            try service.schema(
                profileID: profile, objectNames: nil, detail: detail, offset: 0, limit: 10, maxBytes: bytes, includesRules: rules
            ).objects
        }
        let full = try list(.full, bytes: .max)
        #expect(full.map(\.rules) == [checked, nil] && full.map(\.rulesPending) == [false, true])
        let overview = try list(.overview, bytes: .max)
        #expect(overview.allSatisfy { $0.rules == nil && $0.rulesPending == nil })
        #expect(try list(.full, bytes: .max, rules: false).allSatisfy { $0.rules == nil && $0.rulesPending == nil })
        // Rules count against the size of a page.
        let row = try #require(try store.currentSchemaObjects(profileID: profile, names: ["t0"], offset: 0, limit: 1).rows.first)
        let twoWithoutRules = GraphReader.estimatedSize(of: row, foreignKeys: []) * 2
        #expect(try list(.full, bytes: twoWithoutRules).count == 1)
    }

    @Test func aForeignKeyWithoutAnIndexIsFound() {
        func rules(_ indexes: [TableRules.Index], primaryKey: [String]? = nil) -> TableRules {
            let key = ForeignKeyConstraint(
                source: first, target: TableRef(database: "shop", name: "p"), name: "k", ordinal: 0,
                pairs: [.init(column: "a", referencedColumn: "x"), .init(column: "b", referencedColumn: "y")],
                isEnforced: true, isValidated: true
            )
            let constraints = primaryKey.map { [TableRules.Constraint(name: nil, kind: .primaryKey, columns: $0)] } ?? []
            return TableRules(constraints: constraints, indexes: indexes, foreignKeys: [.init(key)])
        }
        func index(_ parts: [String], method: String? = "btree", _ change: (inout TableRules.Index) -> Void = { _ in }) -> TableRules.Index {
            var index = TableRules.Index(name: "i", method: method, isUnique: false, parts: parts.map { .init($0) })
            change(&index)
            return index
        }
        func findings(_ rules: TableRules, _ driver: DriverID = .postgres) -> [Insight] {
            InsightEngine.analyze(rules: [(first, rules)], dialect: driver)
        }
        let found = findings(rules([]))
        #expect(found.map(\.id) == ["index.unindexed_fk.shop.t0.a-b"] && found.first?.targetName == "t0")
        for covered in [[index(["b", "a", "c"])], [index(["a", "b"], method: nil)]] { #expect(findings(rules(covered)).isEmpty) }
        #expect(findings(rules([], primaryKey: ["a", "b"])).isEmpty)
        let useless = [
            index(["a"]), index(["c", "a", "b"]), index(["a", "b"], method: "gin"), index(["a", "b"]) { $0.filter = "a > 0" },
            index(["a", "b"]) { $0.isValid = false }, index(["a", "b"]) { $0.parts[1].isExpression = true },
        ]
        #expect(findings(rules(useless)).count == 1)
        #expect(findings(rules([]), .mongodb).isEmpty)
    }
}
