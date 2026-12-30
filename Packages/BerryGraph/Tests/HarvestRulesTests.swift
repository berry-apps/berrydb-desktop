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

    /// Whether it has to ask for each table by itself, as MariaDB has to for an
    /// account without a right to the whole database.
    var asksOneByOne = false

    func rulesWithoutKeys(of refs: [TableRef], looks: TableLooks) async throws -> [TableRef: TableRules] {
        var rules = try await rulesWithoutKeys(of: refs)
        guard asksOneByOne else { return rules }
        let asked = looks.take(refs.count)
        catalog.record("looks", asked)
        for ref in refs.dropFirst(asked) {
            rules[ref]?.leaveOpen(["indexes", "constraints", "foreign_keys"])
            rules[ref]?.isBeyondLooks = true
        }
        return rules
    }

    func columnTypes(of refs: [TableRef]) async throws -> [TableRef: [TableRules.Column]] { types.filter { refs.contains($0.key) } }

    func beginCatalogReads() async throws -> CatalogReadScope? { try await catalog.beginCatalogReads() }
    func endCatalogReads(_ scope: CatalogReadScope, commit: Bool) async { await catalog.endCatalogReads(scope, commit: commit) }

    var looks: [Int] { catalog.calls.filter { $0.name == "looks" }.map(\.count) }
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
        #expect(try store.schemaRules(profileID: profile).count == 5)
    }

    /// However many parts the tables are read in.
    @Test func aPassLooksAtNoMoreThanFiftyTablesOneByOne() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 130)
        fake.asksOneByOne = true
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake, chunk: 40)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }
        #expect(fake.looks == [40, 10, 0, 0])
        let report = try FindingsReport.stored(store, profileID: profile, driver: .mysql, place: nil, answers: [], dialect: nil)
        let gaps = report.gaps.filter { $0.check == .indexRepeated }
        #expect(gaps == [FindingGap(check: .indexRepeated, reason: .overLimit(50), tables: 80)])

        // The next pass that reads them all has as many again. It finds the
        // same, so nothing lands.
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { fake.looks.count == 8 }
        #expect(fake.looks == [40, 10, 0, 0, 40, 10, 0, 0])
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

    /// The driver has read a part of the rules when the table is dropped, and
    /// gives that part. A change that the rest of the read finds is recorded.
    @Test func aTableDroppedWithinTheReadOfItsRulesHasNoChangeOfThem() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        fake.rules = [first: checked]
        await fake.gate.open()
        let (store, coordinator, _) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)

        let second = TableRef(database: "shop", name: "t1")
        let (dropped, changed) = (first, [second: checked])
        fake.onRules = { [weak fake] _ in
            fake?.rules = changed
            fake?.catalog.summaries.removeAll { $0.ref == dropped }
            // From the second look on.
            if fake?.ruleReads.count == 3 { fake?.dropped = dropped }
        }
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)
        fake.onRules = nil
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)

        #expect(fake.ruleReads == [2, 2, 2, 1])
        let marks = try store.schemaChangeMarks(profileID: profile)
        #expect(marks.map(\.removed) == [1, 0, 0] && marks.map(\.rulesChanged) == [0, 1, 0])
        let table = SchemaObjectKey(database: "shop", name: "t0", kind: "table")
        #expect(try store.schemaChangeMarks(profileID: profile, of: table).map(\.itemCount) == [1, 1])
    }

    /// The second look then gives a part, and the first reading had all.
    @Test func aTableDroppedWithinTheSecondLookKeepsWhatWasReadFirst() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 1)
        fake.rules = [first: checked]
        await fake.gate.open()
        let (store, coordinator, _) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)

        let changed = TableRules(constraints: [.init(name: "positive", kind: .check, definition: "id > 1")])
        fake.rules = [first: changed]
        fake.onRules = { [weak fake] _ in
            guard let fake, fake.ruleReads.count == 3 else { return }
            fake.rules = [:]
        }
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)

        #expect(fake.ruleReads == [1, 1, 1])
        #expect(try GraphReader(store: store).rules(profileID: profile, of: first) == changed)
        #expect(try store.schemaChangeMarks(profileID: profile).map(\.rulesChanged) == [1, 0])
    }

    /// Only the tables that differ are looked at again.
    @Test func changedRulesAskForNoOtherListing() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 1_200)
        await fake.gate.open()
        let (store, coordinator, _) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)
        #expect(fake.ruleReads == [500, 500, 200])

        fake.rules = Dictionary(uniqueKeysWithValues: fake.catalog.summaries.map { ($0.ref, checked) })
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)
        #expect(fake.ruleReads == [500, 500, 200, 500, 500, 500, 500, 200, 200])
        #expect(fake.catalog.calls.filter { $0.name == "summaries" }.count == 2)
        #expect(try store.schemaChangeMarks(profileID: profile).map(\.rulesChanged) == [1_200, 0])
    }

    /// The tables that follow have as many looks as without it. Ten tables are
    /// not asked for, so nothing of them is compared.
    @Test func theSecondLookAsksForNoTableByItself() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 60)
        fake.asksOneByOne = true
        await fake.gate.open()
        let (_, coordinator, _) = try make(fake, chunk: 30)
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)

        fake.rules = Dictionary(uniqueKeysWithValues: fake.catalog.summaries.map { ($0.ref, checked) })
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)
        #expect(fake.ruleReads == [30, 30, 30, 30, 30, 20])
        #expect(fake.looks == [30, 20, 30, 0, 20, 0])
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
        // The last one is the second look at the table that changed.
        #expect(fake.ruleReads == [2, 2, 2, 1])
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

    /// The rules that an earlier version of the app stored have no comment of
    /// the table. Reading it for the first time changes no table.
    @Test func firstPassAfterTheUpdateRecordsNoChange() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 1 }
        let second = TableRef(database: "shop", name: "t1")
        var (commented, plain) = (TableRules(), TableRules())
        (commented.comment, plain.comment) = ("Orders of the shop", "")
        fake.rules = [first: commented, second: plain]
        _ = await coordinator.request(.userAction, for: profile)
        try await waitUntil { await landings.count == 2 }
        let reader = GraphReader(store: store)
        #expect(try reader.rules(profileID: profile, of: first) == commented)
        #expect(try reader.rules(profileID: profile, of: second) == plain)
        let marks = try store.schemaChangeMarks(profileID: profile)
        #expect(marks.count == 1 && marks.first?.rulesChanged == 0)
    }

    private func view(_ query: String, _ release: String?) -> TableRules {
        var rules = TableRules(viewText: query)
        rules.viewRelease = release
        return rules
    }

    /// The rules that an earlier version of the app stored do not say it, and
    /// an upgrade of the server changes it for every view.
    @Test func theReleaseThatWroteAQueryIsStoredAndNoChange() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 1)
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        for (count, release) in [(1, nil), (2, "14"), (3, "16")] as [(Int, String?)] {
            let rules = view(" SELECT id\n   FROM public.t;", release)
            fake.rules = [first: rules]
            _ = await coordinator.request(.userAction, for: profile)
            try await waitUntil { await landings.count == count }
            #expect(try GraphReader(store: store).rules(profileID: profile, of: first) == rules)
        }
        let marks = try store.schemaChangeMarks(profileID: profile)
        #expect(marks.count == 1 && marks.first?.rulesChanged == 0)
    }

    /// The rules that an earlier version of the app stored do not say it.
    @Test func theKindOfATableIsStoredAndNoChange() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 1)
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        for (count, kind) in [(1, nil), (2, .history), (3, .ordinary)] as [(Int, TableRules.TableKind?)] {
            var rules = TableRules()
            rules.tableKind = kind
            fake.rules = [first: rules]
            _ = await coordinator.request(.userAction, for: profile)
            try await waitUntil { await landings.count == count }
            #expect(try GraphReader(store: store).rules(profileID: profile, of: first) == rules)
        }
        let marks = try store.schemaChangeMarks(profileID: profile)
        #expect(marks.count == 1 && marks.first?.rulesChanged == 0)
        // What is no change is not looked at a second time.
        #expect(fake.ruleReads == [1, 1, 1])
    }

    /// The first pass after an upgrade from PostgreSQL 14 to 16 stores one of
    /// two views and fails at the other.
    @Test func aPassThatStopsHalfWayMakesNoViewLookChanged() async throws {
        let second = TableRef(database: "shop", name: "t1")
        let old = view(" SELECT t.id\n   FROM public.t;", "14"), new = view(" SELECT id\n   FROM public.t;", "16")
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        await fake.gate.open()
        let (store, coordinator, _) = try make(fake, chunk: 1)
        fake.rules = [first: old, second: old]
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)

        fake.rules = [first: new, second: new]
        fake.onRules = { refs in
            if refs.contains(second) { throw DriverError.queryFailed(message: "canceling statement due to statement timeout", code: nil) }
        }
        _ = await coordinator.request(.userAction, for: profile)
        await coordinator.waitUntilIdle(profileID: profile)
        let reader = GraphReader(store: store)
        #expect(try reader.rules(profileID: profile, of: first) == new)
        #expect(try reader.rules(profileID: profile, of: second) == old)

        func facts(_ rules: TableRules?) -> AnnotationFacts {
            let object = SchemaSnapshot.Object(key: SchemaObjectKey(database: "shop", name: "v", kind: "view"), definition: nil, rules: rules)
            return AnnotationFacts(object, column: nil, on: .postgres)
        }
        for ref in [first, second] {
            let now = facts(try reader.rules(profileID: profile, of: ref))
            #expect(now.query != nil)
            // Confirmed before the upgrade, and after it.
            for seen in [old, new] { #expect(now.changed(since: facts(seen), engine: .postgres) ?? [] == [], "\(ref.name)") }
        }
    }

    /// A comment is compared between two schemas. The history of one does not
    /// have it as a change, as with the comments of columns, and keeps the
    /// latest.
    @Test func historyRecordsNoChangeForAComment() async throws {
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        await fake.gate.open()
        let (store, coordinator, landings) = try make(fake)
        for (count, comment) in [(1, "Orders"), (2, "Orders of the shop"), (3, "")] {
            var rules = TableRules()
            rules.comment = comment
            fake.rules = [first: rules]
            _ = await coordinator.request(.userAction, for: profile)
            try await waitUntil { await landings.count == count }
            #expect(try GraphReader(store: store).rules(profileID: profile, of: first)?.comment == comment)
        }
        let marks = try store.schemaChangeMarks(profileID: profile)
        #expect(marks.count == 1 && marks.first?.rulesChanged == 0)
    }

    @Test func rulesOfAnEarlierVersionHaveNoTableComment() throws {
        let json = #"{"columns":[],"constraints":[],"foreign_keys":[],"indexes":[]}"#
        let rules = try #require(TableRules(json: json))
        #expect(rules.comment == nil && rules.unknown == nil)
        #expect(try rules.json() == json)
        #expect(try rules.withoutPasswords().json() == json)
    }

    @Test func tableCommentIsCheckedForPasswords() {
        func rules(_ comment: String) -> TableRules {
            var rules = TableRules()
            rules.comment = comment
            return rules
        }
        let secret = rules("password=hunter2")
        #expect(secret.withoutPasswords().comment == "password=\(SQLSecretRedactor.mask)")
        #expect(secret.withoutSecretComments.comment == TableRules.keptBack)
        #expect(secret.withoutPasswords().withoutSecretComments.comment == TableRules.keptBack)
        #expect(secret.withoutTexts.comment == TableRules.keptBack)

        let plain = rules("Orders of the shop")
        #expect(plain.withoutPasswords() == plain && plain.withoutSecretComments == plain)
        #expect(plain.withoutTexts.comment == TableRules.keptBack)
        // One that is not there is not told outside the app.
        let none = rules("")
        #expect(none.withoutPasswords() == none)
        #expect(none.withoutSecretComments.comment == nil && none.withoutTexts.comment == nil)
    }

    private func given(_ name: String, _ type: String, _ value: String?, givingNumbers: Bool = false) -> String? {
        SchemaDefinition.Column(name: name, type: type, nullable: true, defaultValue: value, primaryKey: false)
            .withoutSecrets(givingNumbers: givingNumbers).defaultValue
    }

    /// As each engine writes them.
    @Test(arguments: ["", "''", "('')", "(N'')", "''::text", "''::character varying(20)", "NULL", "(NULL)", "NULL::character varying"])
    func aDefaultWithoutASecretIsGiven(value: String) {
        #expect(given("smtp_password", "varchar(20)", value) == value)
    }

    @Test(arguments: [
        "'x7Kq'", "('x7Kq')", "''::text || 'x7Kq'", "('' + 'x7Kq')", "secret()", "''''", "' '", "NULLIF('x7Kq', '')", "1234", "'1234'",
    ])
    func theDefaultOfAColumnNamedAfterASecretIsKeptBack(value: String) {
        #expect(given("smtp_password", "varchar(20)", value) == TableRules.keptBack)
        #expect(given("smtp_password", "varchar(20)", value, givingNumbers: true) == TableRules.keptBack)
    }

    /// A PIN is a number as well, so only a reader that asks gets one.
    @Test(arguments: ["90", "((90))", "-1", "'-1'::integer", "0.50"])
    func aNumberIsGivenToAReaderThatAsks(value: String) {
        #expect(given("password_days", "int(11)", value) == TableRules.keptBack)
        #expect(given("password_days", "int(11)", value, givingNumbers: true) == value)
        #expect(given("password_days", "INTEGER", "90 + pin()", givingNumbers: true) == TableRules.keptBack)
    }

    /// Types and defaults as each engine writes them.
    @Test(arguments: [
        // PostgreSQL
        ("bigint", "nextval('token_id_seq'::regclass)"), ("bigint", "nextval('app.token_id_seq'::regclass)"),
        ("integer", #"nextval('app."Token Numbers"'::regclass)"#), ("uuid", "gen_random_uuid()"), ("text", "gen_random_uuid()"),
        ("text", "(gen_random_uuid())::text"), ("character varying(36)", "(gen_random_uuid())::character varying(36)"),
        ("uuid", "uuidv7()"), ("uuid", "uuid_generate_v4()"), ("timestamp with time zone", "now()"),
        ("timestamp without time zone", "(now())::timestamp without time zone"), ("time without time zone", "CURRENT_TIME(3)"),
        ("text", "CURRENT_USER"), ("boolean", "false"), ("boolean", "'t'::boolean"), ("bit(1)", "'0'::\"bit\""),
        // MySQL
        ("varchar(36)", "(uuid())"), ("text", "uuid()"), ("datetime", "CURRENT_TIMESTAMP"), ("timestamp(6)", "CURRENT_TIMESTAMP(6)"),
        ("datetime", "(now() + interval 90 day)"), ("tinyint(1)", "0"), ("bit(1)", "b'0'"), ("varchar(99)", "(current_user())"),
        // MariaDB
        ("timestamp", "current_timestamp()"), ("uuid", "uuid_v7()"), ("bigint(20)", "nextval(`app`.`numbers`)"),
        // SQL Server
        ("varchar(36)", "(newid())"), ("uniqueidentifier", "(newsequentialid())"), ("datetime2(7)", "(sysutcdatetime())"),
        ("datetime", "(dateadd(day,(90),getdate()))"), ("nvarchar(128)", "(suser_sname())"), ("int", "(NEXT VALUE FOR [app].[numbers])"),
        ("bit", "((0))"), ("bit", "(CONVERT([bit],(1)))"),
        // SQLite
        ("TEXT", "CURRENT_DATE"), ("DATETIME", "current_timestamp"), ("INTEGER", "unixepoch()"), ("BOOLEAN", "TRUE"), ("INTEGER", "FALSE"),
    ])
    func aDefaultThatHoldsNoTextIsGiven(type: String, value: String) {
        #expect(given("token_id", type, value) == value)
    }

    /// One more text, or anything that is not known, and the whole is kept
    /// back.
    @Test(arguments: [
        // PostgreSQL
        ("text", "crypt('x7Kq', gen_salt('bf'))"), ("text", "concat('a', 'b')"), ("text", "md5('x7Kq')"),
        ("text", "nextval('s'::regclass) || 'x7Kq'"), ("text", "nextval('x7Kq')"), ("text", "nextval('x7 Kq'::regclass)"),
        ("text", "gen_random_uuid() || 'x7Kq'"), ("text", "(gen_random_uuid())::text || 'x7Kq'"), ("uuid", "uuid_generate_v5(a, 'x7Kq')"),
        ("text", "now() /* x7Kq */"), ("text", "now() -- x7Kq"), ("text", "now()::text COLLATE x7Kq"), ("uuid", "('x7Kq'::text)::uuid"),
        ("uuid", "app.gen_random_uuid()"), ("text", "to_char(now(), 'x7Kq')"), ("timestamp with time zone", "(now() + 'x7Kq'::interval)"),
        ("boolean", "(md5('x7Kq'::text) = 't'::text)"), ("boolean", "f(x7Kq)"), ("bit(16)", "'0001001000110100'::\"bit\""),
        // MySQL gives a text without its quotes.
        ("varchar(36)", "uuid()"), ("varchar(36)", "now()"), ("char(5)", "false"), ("varchar(36)", "CURRENT_TIMESTAMP"),
        ("varchar(36)", "'uuid()'"), ("varchar(36)", "(false)"), ("text", "uuid"), ("text", "user"), ("text", "now(4711)"),
        ("text", "uuid()x7Kq"), ("text", "x7Kquuid()"), ("text", "concat(uuid(), _utf8mb4'x7Kq')"), ("tinyint(1)", "47"),
        ("datetime", "2026-01-01 00:00:00"), ("bigint", "4711"),
        // MariaDB
        ("varchar(36)", "concat(uuid(),'x7Kq')"), ("bigint(20)", "nextval('x7Kq')"), ("bigint(20)", "nextval(`a`) + 4711"),
        // SQL Server
        ("varbinary(32)", "(hashbytes('SHA2_256',N'x7Kq'))"), ("varchar(36)", "(newid()+'x7Kq')"), ("int", "next value for money"),
        ("int", "(NEXT VALUE FOR [a]+(4711))"), ("varchar(36)", "(CONVERT([varchar](36),newid()))"), ("bit", "(f([x7Kq]))"),
        // SQLite
        ("TEXT", "datetime('now')"), ("TEXT", "lower(hex(randomblob(16)))"), ("TEXT", "CURRENT_TIMESTAMP || 'x7Kq'"), ("BOOLEAN", "x7Kq"),
        ("BOOLEAN", "\"x7Kq\""), ("BOOLEAN", "4711"), ("BOOLEAN", "(4711)"), ("BOOLEAN", "47.11"), ("BOOLEAN", "1+1"), ("DATETIME", "x7Kq"), ("TEXT", "()"),
    ])
    func aDefaultThatMayHoldATextIsKeptBack(type: String, value: String) {
        #expect(given("token_id", type, value) == TableRules.keptBack)
    }

    @Test func anotherDefaultIsGivenWithoutItsPassword() {
        #expect(given("state", "text", "'open'") == "'open'" && given("smtp_password", "text", nil) == nil)
        #expect(given("source", "text", "'host=db password=x7Kq'")?.contains("x7Kq") == false)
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
        #expect(try store.schemaRules(profileID: profile).count == 3)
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
        #expect(try store.schemaRules(profileID: profile).count == 4)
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

    @Test func aForeignKeyWithoutAnIndexIsFound() throws {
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
        func findings(_ rules: TableRules, _ engine: SchemaSnapshot.Engine = .postgres) throws -> [Finding] {
            let table = Compared.table("t0", in: "shop", [Compared.column("a")], rules: rules)
            return try CatalogChecks.run(on: Compared.snapshot(engine, [table]), dialect: nil, checks: [.foreignKeyUnindexed]).found
        }
        let found = try findings(rules([]))
        #expect(found.map(\.formerIDs) == [["index.unindexed_fk.shop.t0.a-b"]] && found.first?.table.name == "t0")
        for covered in [[index(["b", "a", "c"])], [index(["a", "b"], method: nil)]] { #expect(try findings(rules(covered)).isEmpty) }
        #expect(try findings(rules([], primaryKey: ["a", "b"])).isEmpty)
        let useless = [
            index(["a"]), index(["c", "a", "b"]), index(["a", "b"], method: "gin"), index(["a", "b"]) { $0.filter = "a > 0" },
            index(["a", "b"]) { $0.isValid = false }, index(["a", "b"]) { $0.parts[1].isExpression = true },
        ]
        #expect(try findings(rules(useless)).count == 1)
        // The primary key of a SQLite table may be among what is not known.
        var unread = rules([])
        unread.unknown = ["columns", "constraints", "options"]
        #expect(try findings(unread, .sqlite).isEmpty)
        // MariaDB can keep back the checks alone.
        unread.unknown = ["checks"]
        #expect(try findings(unread, .mysql).count == 1)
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
        column.exactType = "nvarchar(50)"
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
