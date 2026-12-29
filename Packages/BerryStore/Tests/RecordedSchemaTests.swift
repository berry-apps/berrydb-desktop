import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Recorded schema of an instant")
struct RecordedSchemaTests {
    private let profile = UUID()

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    /// What a pass at `date` writes: the list, a definition for each table and
    /// the rules.
    private func pass(_ tables: [String: (columns: String, rules: String?)], at date: Date, in store: BerryStore) throws {
        let listed = tables.map { SchemaListedObject(database: "shop", name: $0.key, kind: "table", fingerprint: $0.value.columns) }
        _ = try store.applySchemaListing(profileID: profile, objects: listed, relations: [], now: date)
        let details = tables.map { name, table in
            SchemaDetailWrite(
                database: "shop", name: name, kind: "table", fingerprint: table.columns, definitionHash: table.columns,
                definition: table.columns, columnText: "", indexText: ""
            )
        }
        _ = try store.applySchemaDetails(profileID: profile, details: details, now: date, changeID: nil)
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = date }
        let rules = tables.compactMap { name, table in
            table.rules.map { SchemaRulesRecord(database: "shop", name: name, kind: "table", rules: $0) }
        }
        // No difference is told, as for the comment of a column.
        try store.applySchemaRules(
            profileID: profile, rules: rules, scope: nil, history: .init(now: date, readAt: date) { _, _ in .none }
        )
    }

    private func rows(_ store: BerryStore, at date: Date) throws -> RecordedSchemaRows {
        try #require(try store.recordedSchema(profileID: profile, asOf: date)?.rows)
    }

    private func rules(_ store: BerryStore, at date: Date) throws -> [String: String] {
        let found = try rows(store, at: date).rules.map { ($0.name, $0.rules) }
        #expect(Set(found.map(\.0)).count == found.count, "two texts for one table")
        return Dictionary(found, uniquingKeysWith: { first, _ in first })
    }

    @Test("Case 9: the rules of an instant are those of then, also where the list of changes has no entry")
    func rulesAreKeptWithTheirTime() throws {
        let store = try BerryStore(path: ":memory:")
        try pass(["orders": ("a", "old comment"), "notes": ("n", "note")], at: day(1), in: store)
        try pass(["orders": ("a", "new comment"), "notes": ("n", "note")], at: day(2), in: store)
        // The next version of the table comes with rules of its own.
        try pass(["orders": ("b", "newest"), "notes": ("n", "note")], at: day(3), in: store)
        try pass(["orders": ("b", "newest")], at: day(4), in: store)
        #expect(try rules(store, at: day(1)) == ["orders": "old comment", "notes": "note"])
        #expect(try rules(store, at: day(2.5)) == ["orders": "new comment", "notes": "note"])
        #expect(try rules(store, at: day(3)) == ["orders": "newest", "notes": "note"])
        #expect(try rules(store, at: day(4)) == ["orders": "newest"])
        #expect(try rows(store, at: day(3)).objects.map(\.name) == ["notes", "orders"])
        #expect(try rows(store, at: day(4)).objects.map(\.definition) == ["b"])
        #expect(try store.schemaChangeMarks(profileID: profile).map(\.rulesChanged) == [0, 0, 0])
    }

    @Test("Case 7: rules that were read later than the table are not known for the time before")
    func rulesReadLaterAreNotKnownBefore() throws {
        let store = try BerryStore(path: ":memory:")
        try pass(["orders": ("a", nil)], at: day(1), in: store)
        try pass(["orders": ("a", "first")], at: day(2), in: store)
        #expect(try rules(store, at: day(1)).isEmpty && rules(store, at: day(2)) == ["orders": "first"])
        // The table changed and its new rules could not be read.
        try pass(["orders": ("b", nil)], at: day(3), in: store)
        #expect(try rules(store, at: day(2.5)) == ["orders": "first"] && rules(store, at: day(3)).isEmpty)
        // A table that was dropped and made again does not lend its rules.
        try pass([:], at: day(4), in: store)
        try pass(["orders": ("a", nil)], at: day(5), in: store)
        #expect(try rules(store, at: day(5)).isEmpty && rules(store, at: day(2.5)) == ["orders": "first"])
    }

    @Test("Case 7: rules that were read long after their version are not known for the time between")
    func rulesReadLongAfterTheirVersionAreNotDatedBack() throws {
        let store = try BerryStore(path: ":memory:")
        try pass(["orders": ("a", "first")], at: day(1), in: store)
        // The table is recorded and the reading of its rules does not end. A
        // check is added on day 9, and the next pass finds the table as it was.
        try pass(["orders": ("b", nil)], at: day(5), in: store)
        try pass(["orders": ("b", "with a check of day 9")], at: day(10), in: store)
        #expect(try rules(store, at: day(4)) == ["orders": "first"])
        #expect(try rules(store, at: day(5)).isEmpty && rules(store, at: day(6)).isEmpty && rules(store, at: day(9.5)).isEmpty)
        #expect(try rules(store, at: day(10)) == ["orders": "with a check of day 9"])
    }

    @Test("Case 7: rules that the next pass reads at once are those of the version, whatever the fractions of a second")
    func rulesReadByThePassThatFollowsBelongToTheVersion() throws {
        let store = try BerryStore(path: ":memory:")
        try pass(["orders": ("a", "first")], at: day(1), in: store)
        let (stopped, next) = (day(2).addingTimeInterval(0.123_456), day(2).addingTimeInterval(1.654_321))
        try pass(["orders": ("b", nil)], at: stopped, in: store)
        try pass(["orders": ("b", nil)], at: next, in: store)
        let record = SchemaRulesRecord(database: "shop", name: "orders", kind: "table", rules: "second")
        try store.applySchemaRules(
            profileID: profile, rules: [record], scope: nil, history: .init(now: next, readAt: next, openSince: stopped) { _, _ in .none }
        )
        #expect(try rules(store, at: day(2).addingTimeInterval(1)) == ["orders": "second"])
    }

    @Test("Case 7: rules that another version of the app wrote without a time are known from the next reading on")
    func rulesWithoutATimeAreReadAgain() throws {
        let store = try BerryStore(path: ":memory:")
        try pass(["orders": ("a", "x")], at: day(1), in: store)
        try store.write { try $0.execute(sql: "UPDATE schema_object_rules SET recordedFrom = NULL") }
        #expect(try store.schemaObjectsByRules(profileID: profile).map(\.hasRules) == [false])
        try pass(["orders": ("a", "x")], at: day(3), in: store)
        #expect(try rules(store, at: day(2)).isEmpty && rules(store, at: day(3)) == ["orders": "x"])
        #expect(try store.schemaObjectsByRules(profileID: profile).map(\.hasRules) == [true])
    }

    @Test("Cases 3, 5 and 6: the span begins with the first table and ends with the last check")
    func theSpanIsThatOfTheHistory() throws {
        let store = try BerryStore(path: ":memory:")
        #expect(try store.recordedSchemaSpan(profileID: profile) == nil)
        #expect(try store.recordedSchema(profileID: profile, asOf: day(1)) == nil)
        try pass(["orders": ("a", "x")], at: day(2), in: store)
        try pass(["orders": ("a", "x")], at: day(5), in: store)
        #expect(try store.recordedSchemaSpan(profileID: profile) == RecordedSchemaSpan(from: day(2), to: day(5)))
        let early = try #require(try store.recordedSchema(profileID: profile, asOf: day(1)))
        #expect(early.rows == nil && early.span.from == day(2))
        let late = try #require(try store.recordedSchema(profileID: profile, asOf: day(9)))
        #expect(late.asOf == day(5) && late.rows?.objects.count == 1)
    }

    @Test("Case 6: a date between two checks says which of them the state is from")
    func aDateBetweenTwoChecksSaysSo() throws {
        let store = try BerryStore(path: ":memory:")
        try pass(["orders": ("a", "x")], at: day(1), in: store)
        try pass(["orders": ("a", "x")], at: day(8), in: store)
        try pass(["orders": ("b", "x")], at: day(20), in: store)
        #expect(try rows(store, at: day(10)).unchecked == RecordedSchemaSpan(from: day(8), to: day(20)))
        // Nothing had changed at the next check, or the date is a check.
        for date in [day(1), day(5), day(8), day(20), day(30)] { #expect(try rows(store, at: date).unchecked == nil, "\(date)") }
        // A pass that stopped after the list is no check.
        _ = try store.applySchemaListing(profileID: profile, objects: [], relations: [], now: day(25))
        try pass([:], at: day(30), in: store)
        #expect(try rows(store, at: day(22)).unchecked == RecordedSchemaSpan(from: day(20), to: day(25)))
    }

    @Test("Case 4: what was deleted, by age or by number, moves the earliest date")
    func theEarliestDateFollowsWhatIsDeleted() throws {
        let store = try BerryStore(path: ":memory:")
        for number in 1...6 { try pass(["orders": ("v\(number)", "x")], at: day(Double(number)), in: store) }
        // The versions of the days 1 to 5 ended on the days 2 to 6.
        try store.pruneSchemaHistory(profileID: profile, olderThan: day(2.5), keepingAtMost: 100)
        #expect(try store.recordedSchemaSpan(profileID: profile)?.from == day(2))
        #expect(try rows(store, at: day(2)).objects.map(\.definition) == ["v2"])
        #expect(try store.recordedSchema(profileID: profile, asOf: day(1.5))?.rows == nil)
        // Within the days that are kept, but beyond their number.
        try store.pruneSchemaHistory(profileID: profile, olderThan: day(2.5), keepingAtMost: 1)
        #expect(try store.recordedSchemaSpan(profileID: profile)?.from == day(5))
        #expect(try rows(store, at: day(5)).objects.map(\.definition) == ["v5"])
        #expect(try store.recordedSchema(profileID: profile, asOf: day(4.5))?.rows == nil)
        // Nothing more to delete leaves it.
        try store.pruneSchemaHistory(profileID: profile, olderThan: day(2.5), keepingAtMost: 1)
        #expect(try store.recordedSchemaSpan(profileID: profile)?.from == day(5))
    }

    @Test("Case 8: every scope from the instant until now is given, a new one from the first check on")
    func theScopesSinceThenAreGiven() throws {
        let store = try BerryStore(path: ":memory:")
        try pass(["orders": ("a", "x")], at: day(1), in: store)
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop"], now: day(2))
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop"], now: day(2.5))
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop", "audit"], now: day(3))
        try pass(["orders": ("a", "x")], at: day(4), in: store)
        let all = #"["shop","audit"]"#, one = #"["shop"]"#
        #expect(try rows(store, at: day(1)).scopes == [all, nil, one])
        // Chosen on day 3, and not read before day 4.
        #expect(try rows(store, at: day(3.5)).scopes == [all, nil, one])
        #expect(try rows(store, at: day(4)).scopes == [all])
        // Chosen after the last check.
        try store.saveSchemaScope(profileID: profile, selectedSchemas: nil, now: day(5))
        #expect(try rows(store, at: day(9)).scopes == [nil, all])
    }

    @Test("Case 7: facts of the database count from when they were read, and go with the connection")
    func factsOfTheDatabaseAreKept() throws {
        let store = try BerryStore(path: ":memory:")
        try store.recordCatalogFacts("lost", profileID: profile, at: day(1))
        #expect(try !store.hasCatalogFacts(profileID: profile))
        try pass(["orders": ("a", "x")], at: day(1), in: store)
        for (number, facts) in [(2.0, "C"), (3, "C"), (4, "en_US")] {
            try store.recordCatalogFacts(facts, profileID: profile, at: day(number))
        }
        try pass(["orders": ("a", "y")], at: day(5), in: store)
        #expect(try rows(store, at: day(1)).facts == nil && rows(store, at: day(1)).latestFacts == "en_US")
        #expect(try rows(store, at: day(3)).facts == "C" && rows(store, at: day(4)).facts == "en_US")
        #expect(try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM schema_catalog_facts") } == 2)

        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop"], now: day(6))
        try store.deleteSchemaGraph(profileID: profile)
        for table in ["schema_rules_version", "schema_catalog_facts", "schema_scope_change"] {
            #expect(try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") } == 0, "\(table)")
        }
    }

    /// A store of a released version can have deleted details already.
    @Test("Case 4: an older store trusts only the days that were surely kept")
    func anOlderStoreTrustsTheDaysThatWereKept() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v230-schema-comparison")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO schema_object (profileID, database, name, kind, searchName, firstSeen) VALUES (?, 'shop', 'a', 'table', 'a', ?)
                """, arguments: [profile, day(1)])
            try db.execute(sql: "INSERT INTO schema_graph_state (profileID, lastCheckedAt) VALUES (?, ?)", arguments: [profile, day(200)])
        }
        try BerryStore.migrator.migrate(queue)
        let store = BerryStore(dbQueue: queue)
        #expect(try store.recordedSchemaSpan(profileID: profile)?.from == day(110))
        // The next check does not take it back.
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = day(201) }
        #expect(try store.recordedSchemaSpan(profileID: profile) == RecordedSchemaSpan(from: day(110), to: day(201)))
    }

    /// Such a version deletes details without saying so.
    @Test("Case 4: after a released version used the store only the days that it surely kept are trusted")
    func aReleasedVersionInBetweenMovesTheEarliestDate() throws {
        let store = try BerryStore(path: ":memory:")
        try pass(["orders": ("v0", "x")], at: day(0), in: store)
        try pass(["orders": ("v1", "x")], at: day(1), in: store)
        #expect(try store.recordedSchemaSpan(profileID: profile)?.from == day(0))
        try store.write { db in
            try db.execute(sql: "DELETE FROM schema_object WHERE removedAt IS NOT NULL")
            try db.execute(sql: "UPDATE schema_graph_state SET lastCheckedAt = ?", arguments: [day(92)])
        }
        let moved = try #require(try store.recordedSchemaSpan(profileID: profile))
        #expect(moved == RecordedSchemaSpan(from: day(2), to: day(92)))
        try pass(["orders": ("v1", "x")], at: day(93), in: store)
        #expect(try store.recordedSchemaSpan(profileID: profile) == RecordedSchemaSpan(from: day(2), to: day(93)))
        #expect(try store.recordedSchema(profileID: profile, asOf: day(0))?.rows == nil)
    }

    /// Routines are read after the tables and tell nothing about them.
    @Test func aChangeOfRoutinesLeavesNoDoubtAboutTheTables() throws {
        let store = try BerryStore(path: ":memory:")
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        let total = SchemaRoutineKey(database: "shop", name: "total", kind: "procedure")
        func list(_ keys: [SchemaRoutineKey], at date: Date) throws {
            let entries = keys.map { (key: $0, mark: Optional("1"), maskedFacts: "{}", isRebuilt: false) }
            _ = try store.applyRoutineListing(
                profileID: profile, entries: entries, isWhole: true, listGaps: nil, place: "db.example", scope: nil, now: date
            )
        }
        try pass(["orders": ("v0", "x")], at: day(1), in: store)
        try list([], at: day(1))
        try pass(["orders": ("v0", "x")], at: day(3), in: store)
        try list([total], at: day(3))

        let marks = try store.schemaChangeMarks(profileID: profile)
        #expect(marks.map(\.at) == [day(3), day(1)] && marks.map(\.routinesAdded) == [1, 0])
        #expect(try rows(store, at: day(2)).unchecked == nil)
        #expect(try store.recordedSchemaSpan(profileID: profile) == RecordedSchemaSpan(from: day(1), to: day(3)))
    }

    @Test("Case 21: the next pass over SQL Server reads the rules of every table, for their lengths")
    func theVersionOfSQLServerConnectionsIsForgotten() throws {
        let queue = try DatabaseQueue(configuration: BerryStoreMigrationRecoveryTests.configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v240-recorded-schema")
        let (server, other) = (UUID(), UUID())
        try queue.write { db in
            for (id, driver) in [(server, "sqlserver"), (other, "postgres")] {
                try db.execute(
                    sql: "INSERT INTO connection_profile (id, driverID, name, sortOrder, createdAt, tlsMode, sshEnabled, historyEnabled, elasticsearchAPIKeyEnabled) VALUES (?, ?, ?, 0, ?, 'prefer', 0, 1, 0)",
                    arguments: [id, driver, driver, day(0)]
                )
                try db.execute(
                    sql: "INSERT INTO schema_graph_state (profileID, versionToken, lastCheckedAt) VALUES (?, 'v1', ?)", arguments: [id, day(1)]
                )
            }
        }
        try BerryStore.migrator.migrate(queue)
        let left = try queue.read { try UUID.fetchAll($0, sql: "SELECT profileID FROM schema_graph_state WHERE versionToken IS NOT NULL") }
        #expect(left == [other])
    }
}
