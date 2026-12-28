import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

/// The scripted catalog of the harvest tests with rules beside it.
final class RulesIntrospector: TableRulesReading, ColumnTypeReading, CatalogReadScoping, @unchecked Sendable {
    let catalog = ScriptedIntrospector()
    private let lock = NSLock()
    private var stored: [TableRef: TableRules] = [:]
    var rules: [TableRef: TableRules] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    var failure: (any Error)?
    /// The types that the details name without their length.
    var types: [TableRef: [TableRules.Column]] = [:]
    /// Runs before the rules of some tables are given, and may throw.
    var onRules: (@Sendable (_ refs: [TableRef]) throws -> Void)?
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
    var keys: [ForeignKeyConstraint] = []
    /// Dropped by somebody else right after the first read, of its rules or
    /// of its keys.
    var dropped: TableRef?
    private var hasRead = false
    private func isGone(_ ref: TableRef) -> Bool { hasRead && ref == dropped }

    func foreignKeyConstraints(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
        defer { hasRead = true }
        return keys.filter { !isGone($0.source) }
    }

    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        defer { hasRead = true }
        catalog.record("rules", refs.count)
        await gate.wait()
        try Task.checkCancellation()
        if let failure {
            catalog.record("refused rules")
            throw failure
        }
        try onRules?(refs)
        let known = rules
        return Dictionary(uniqueKeysWithValues: refs.filter { !isGone($0) }.map { ($0, known[$0] ?? TableRules()) })
    }

    func columnTypes(of refs: [TableRef]) async throws -> [TableRef: [TableRules.Column]] { types.filter { refs.contains($0.key) } }

    func beginCatalogReads() async throws -> CatalogReadScope? { try await catalog.beginCatalogReads() }
    func endCatalogReads(_ scope: CatalogReadScope, commit: Bool) async { await catalog.endCatalogReads(scope, commit: commit) }

    var ruleReads: [Int] { catalog.calls.filter { $0.name == "rules" }.map(\.count) }
}

/// Counts the calls of `onRulesRead`.
actor Landings {
    private(set) var count = 0
    func add() { count += 1 }
}

@Suite("Harvest of rules")
struct HarvestRulesTests {
    /// A table without its keys would be stored as one that lost them, a
    /// change that nobody made, right before the change that drops it.
    @Test func aTableDroppedDuringTheReadIsLeftOut() async throws {
        let reader = RulesIntrospector()
        await reader.gate.open()
        let orders = TableRef(database: "shop", name: "orders"), customers = TableRef(database: "shop", name: "customers")
        reader.keys = [ForeignKeyConstraint(
            source: orders, target: customers, ordinal: 0, pairs: [.init(column: "customer_id", referencedColumn: "id")],
            onDelete: nil, onUpdate: nil, isEnforced: nil, isValidated: nil
        )]
        #expect(try await reader.tableRules([orders, customers])[orders]?.foreignKeys.count == 1)

        let losing = RulesIntrospector()
        losing.keys = reader.keys
        losing.dropped = orders
        await losing.gate.open()
        #expect(try await Set(losing.tableRules([orders, customers]).keys) == [customers])
    }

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

    /// The fingerprint of a table does not see its checks, so the pass finds
    /// the schema unchanged. The check is recorded all the same, on its own:
    /// the rules had been read to the end before.
    @Test func aChangedCheckIsReadAndRecordedByAPassThatFindsNothingElse() async throws {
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
        let marks = try store.schemaChangeMarks(profileID: profile)
        #expect(marks.map(\.rulesChanged) == [1, 0])
        #expect(marks.map(\.added) == [0, 2])
    }

    /// The table `name` gets another type of its column.
    private func change(_ name: String, in fake: RulesIntrospector, to type: String) throws {
        let ref = TableRef(database: "shop", name: name)
        let place = try #require(fake.catalog.summaries.firstIndex { $0.ref == ref })
        fake.catalog.summaries[place] = SchemaObjectSummary(ref: ref, kind: .table, fingerprint: type)
        let column = ColumnInfo(name: "id", declaredType: type, isNullable: false, defaultValue: nil, isPrimaryKey: true)
        fake.catalog.details[ref] = TableDetail(ref: ref, columns: [column], indexes: [], foreignKeys: [])
    }

    /// Whichever pass gets to read the rules, one change is one entry, also
    /// where the second pass finds the version of the catalog that the first
    /// one stored.
    @Test(arguments: [false, true])
    func rulesOfAReadingThatWasStoppedBelongToTheChangeOfItsPass(hasVersions: Bool) async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 3)
        fake.catalog.token = hasVersions ? "v1" : nil
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }

        // The type of one table and the checks of two changed together, and
        // the next request comes before the checks are read.
        await fake.gate.close()
        try change("t0", in: fake, to: "bigint")
        fake.catalog.token = hasVersions ? "v2" : nil
        fake.rules = [first: checked, TableRef(database: "shop", name: "t1"): checked]
        guard case .updated = await coordinator.request(.userAction, for: profile) else { Issue.record("no change"); return }
        try await waitUntil { fake.ruleReads.count == 2 }
        let next = Task { await coordinator.request(.ownDDL, for: profile) }
        try await waitUntil { await coordinator.waitingCount == 1 }
        await fake.gate.open()
        guard case .unchanged = await next.value else { Issue.record("a second change"); return }
        try await waitUntil { await landings.count == 2 }

        let marks = try store.schemaChangeMarks(profileID: profile)
        try #require(marks.count == 2)
        #expect(marks[0].changed == 1 && marks[0].rulesChanged == 1)
        let found = try store.schemaRulesChanges(profileID: profile, changeID: try #require(marks[0].id), limit: 10)
        #expect(found.map(\.object.name).sorted() == ["t0", "t1"])
        // The change covers the time until its rules were read.
        let finished = try #require(marks[0].finishedAt)
        #expect(finished >= marks[0].at)
    }

    /// The version of the catalog was stored before the rules were read, so it
    /// does not tell that they are older.
    @Test func rulesThatCouldNotBeReadAreReadByTheNextPass() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        fake.catalog.token = "v1"
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }

        fake.rules = [first: checked]
        fake.failure = DriverError.queryFailed(message: "timeout", code: nil)
        fake.catalog.token = "v2"
        _ = await coordinator.request(.ownDDL, for: profile)
        try await waitUntil { fake.catalog.calls.contains { $0.name == "refused rules" } }
        fake.failure = nil
        _ = await coordinator.request(.ownDDL, for: profile)
        try await waitUntil { await landings.count == 2 }
        #expect(try GraphReader(store: store).rules(profileID: profile, of: first) == checked)
        let marks = try store.schemaChangeMarks(profileID: profile)
        try #require(marks.count == 2)
        // The check can be as old as the last reading that saw the rules.
        #expect(marks[0].rulesChanged == 1 && marks[0].previousCheckAt == marks[1].at)

        // Read to the end, they are not read again for the same version.
        _ = await coordinator.request(.ownDDL, for: profile)
        _ = await coordinator.request(.ownDDL, for: profile)
        #expect(fake.ruleReads == [2, 2, 2])
    }

    /// Rules of an earlier version of the app have no lengths. Reading them
    /// for the first time changes no table; a wider column does.
    @Test("Case 21: the first reading of lengths is no change, and a widened column is one")
    func aWidenedColumnIsAChangeOnceItsLengthIsKnown() async throws {
        func typed(_ type: String) -> [TableRef: [TableRules.Column]] {
            var name = TableRules.Column(name: "name")
            name.exactType = type
            return [first: [TableRules.Column(name: "id"), name]]
        }
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }
        fake.types = typed("nvarchar(50)")
        _ = await coordinator.request(.ownDDL, for: profile)
        try await waitUntil { await landings.count == 2 }
        #expect(try store.schemaChangeMarks(profileID: profile).count == 1)
        #expect(try GraphReader(store: store).rules(profileID: profile, of: first)?.columns.map(\.exactType) == ["nvarchar(50)"])

        fake.types = typed("nvarchar(100)")
        _ = await coordinator.request(.ownDDL, for: profile)
        try await waitUntil { await landings.count == 3 }
        let marks = try store.schemaChangeMarks(profileID: profile)
        try #require(marks.count == 2)
        #expect(marks[0].rulesChanged == 1)
        let mark = try #require(marks[0].id)
        let change = try #require(try store.schemaRulesChanges(profileID: profile, changeID: mark, limit: 5).first)
        let texts = try #require(try store.schemaRulesTexts(ids: [change.id])[change.id])
        let (before, after) = (try #require(TableRules(json: texts.before)), try #require(TableRules(json: texts.after)))
        let facts = TableRuleChange.all(from: before, to: after).flatMap(\.facts)
        #expect(facts == [.init(name: "exact_type", before: "nvarchar(50)", after: "nvarchar(100)", isUnreadable: nil)])
    }

    /// What is stored also reaches the assistant and MCP clients.
    @Test func thePasswordInTheQueryOfAViewIsNotStored() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 1)
        await fake.gate.open()
        func rules(_ password: String) -> TableRules {
            let source = "dblink('host=db password=\(password)', 'SELECT 1')"
            var index = TableRules.Index(name: "i", method: nil, isUnique: false, parts: [.init("id"), .init(source, isExpression: true)])
            index.filter = "id > 0"
            index.properties = ["COMMENT \(source)"]
            var column = TableRules.Column(name: "id")
            column.comment = "from \(source)"
            return TableRules(
                columns: [column], constraints: [.init(name: "c", kind: .check, definition: "id > 0")], indexes: [index],
                viewText: "SELECT * FROM \(source) AS r (a int)"
            )
        }
        fake.rules = [first: rules("hunter2")]
        let (store, coordinator, landings) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }
        let stored = try #require(try store.schemaRules(profileID: profile).first?.rules)
        #expect(!stored.contains("hunter2"))
        // The rest is as the server gave it.
        #expect(TableRules(json: stored) == rules(SQLSecretRedactor.mask))
    }

    /// A pass that found a change of its own leaves the rules of the one
    /// before where they belong.
    @Test func rulesOfTwoChangesAreRecordedWithTheirOwn() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        await fake.gate.open()
        let clock = ManualClock()
        let store = try BerryStore(path: ":memory:")
        let landings = Landings()
        let coordinator = HarvestCoordinator(
            store: store, introspector: { _ in fake }, onRulesRead: { _ in await landings.add() }, now: { clock.now }
        )
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }

        await fake.gate.close()
        clock.advance(by: 60)
        try change("t0", in: fake, to: "bigint")
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { fake.ruleReads.count == 2 }
        clock.advance(by: 60)
        try change("t1", in: fake, to: "bigint")
        fake.rules = [first: checked, TableRef(database: "shop", name: "t1"): checked]
        let next = Task { await coordinator.request(.ownDDL, for: profile) }
        try await waitUntil { await coordinator.waitingCount == 1 }
        await fake.gate.open()
        guard case .updated = await next.value else { Issue.record("no second change"); return }
        try await waitUntil { await landings.count == 2 }

        let marks = try store.schemaChangeMarks(profileID: profile)
        try #require(marks.count == 3)
        #expect(marks.map(\.rulesChanged) == [0, 0, 0])
        func names(_ mark: SchemaChangeRecord) throws -> [String] {
            try store.schemaRulesChanges(profileID: profile, changeID: try #require(mark.id), limit: 10).map(\.object.name)
        }
        #expect(try names(marks[0]) == ["t1"])
        #expect(try names(marks[1]) == ["t0"])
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
        #expect(found.first?.targetSchema == "shop")
        for covered in [[index(["b", "a", "c"])], [index(["a", "b"], method: nil)]] { #expect(findings(rules(covered)).isEmpty) }
        #expect(findings(rules([], primaryKey: ["a", "b"])).isEmpty)
        let useless = [
            index(["a"]), index(["c", "a", "b"]), index(["a", "b"], method: "gin"), index(["a", "b"]) { $0.filter = "a > 0" },
            index(["a", "b"]) { $0.isValid = false }, index(["a", "b"]) { $0.parts[1].isExpression = true },
        ]
        #expect(findings(rules(useless)).count == 1)
        #expect(findings(rules([]), .mongodb).isEmpty)
        // The primary key of a SQLite table may be among what is not known.
        var unread = rules([])
        unread.unknown = ["columns", "constraints", "options"]
        #expect(findings(unread, .sqlite).isEmpty)
        // MariaDB can keep back the checks alone.
        unread.unknown = ["checks"]
        #expect(findings(unread, .mysql).count == 1)
    }

    /// Every text of the rules holds the word "secret", and nothing else does.
    @Test func theRulesWithoutTheirTextsKeepTheirFacts() throws {
        var column = TableRules.Column(name: "email")
        column.collation = "C"
        column.comment = "secret comment"
        column.expression = "lower(secret)"
        column.generation = .stored
        column.identity = "AUTO_INCREMENT"
        column.onUpdate = "CURRENT_TIMESTAMP"
        column.isInvisible = true
        column.unknown = ["default"]
        var check = TableRules.Constraint(name: "vip", kind: .check, columns: ["email"], definition: "secret > 1")
        check.isEnforced = false
        check.isValidated = false
        let hidden = TableRules.Constraint(name: "gone", kind: .check)
        var index = TableRules.Index(name: "open", method: "btree", isUnique: true)
        index.parts = [.init("id", options: "DESC"), .init("left(secret)", isExpression: true, options: "DESC")]
        index.included = ["note"]
        index.filter = "state = 'secret'"
        index.properties = ["NULLS NOT DISTINCT", "COMMENT 'secret'"]
        index.isValid = false
        let key = ForeignKeyConstraint(
            source: first, target: TableRef(database: "shop", name: "p"), name: "k", ordinal: 0,
            pairs: [.init(column: "a", referencedColumn: "x")], onDelete: .cascade, isEnforced: true, isValidated: false
        )
        var rules = TableRules(
            columns: [column], constraints: [check, hidden], indexes: [index], foreignKeys: [.init(key)], viewText: "SELECT secret",
            unknown: ["options"]
        )
        rules.options = ["STRICT", "using fts5(secret)"]
        rules.collation = "utf8mb4_bin"

        let given = rules.withoutTexts
        #expect(try !given.json().contains("secret"))
        let kept = TableRules.keptBack
        #expect(given.viewText == kept && given.options == ["STRICT", kept] && given.collation == "utf8mb4_bin")
        #expect(given.unknown == ["options"] && given.foreignKeys == rules.foreignKeys)
        column.comment = kept
        column.expression = kept
        #expect(given.columns == [column])
        // One the server did not give is not among those kept back.
        check.definition = kept
        #expect(given.constraints == [check, hidden])
        index.parts[1] = .init(kept, isExpression: true, options: "DESC")
        index.filter = kept
        index.properties = ["NULLS NOT DISTINCT", kept]
        #expect(given.indexes == [index])

        // What a key says beside its columns is no value.
        let keys: [TableRules.Constraint] = [
            .init(name: "PRIMARY", kind: .primaryKey, columns: ["id"]),
            .init(name: "p", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)"),
            .init(name: "u", kind: .unique, columns: ["a"], definition: #"UNIQUE ("it's") DEFERRABLE INITIALLY DEFERRED"#),
        ]
        #expect(TableRules(constraints: keys).withoutTexts.constraints == keys)
        let texts: [TableRules.Constraint] = [
            .init(name: "u", kind: .unique, columns: ["a"], definition: "UNIQUE (a /* secret */)"),
            .init(name: "u", kind: .unique, columns: ["a"], definition: "UNIQUE (a) -- secret"),
            .init(name: "e", kind: .exclusion, definition: "EXCLUDE USING gist (a WITH =)"),
            .init(name: "c", kind: .check, definition: "a > 1"),
        ]
        #expect(TableRules(constraints: texts).withoutTexts.constraints.map(\.definition) == [kept, kept, kept, kept])

        let named = given.namingWhatKeysLack
        #expect(named.foreignKeys.map(\.unknown) == [["on_update"]] && rules.foreignKeys.map(\.unknown) == [nil])
        #expect(try named.json().contains(#""unknown":["on_update"]"#))
    }
}
