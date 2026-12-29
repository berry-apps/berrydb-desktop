import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("History of the rules of tables")
struct SchemaRulesHistoryTests {
    private let profile = UUID()
    private let t1 = Date(timeIntervalSince1970: 1_000)
    private let t2 = Date(timeIntervalSince1970: 2_000)
    private let t3 = Date(timeIntervalSince1970: 3_000)

    private func store(_ names: [String] = ["a", "b"]) throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try list(names, at: t1, in: store)
        return store
    }

    private func list(_ names: [String], at now: Date, in store: BerryStore) throws {
        let objects = names.map { SchemaListedObject(database: "shop", name: $0, kind: "table", fingerprint: "f") }
        _ = try store.applySchemaListing(profileID: profile, objects: objects, relations: [], now: now)
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = now }
    }

    private func read(_ rules: [String: String], at now: Date, in store: BerryStore) throws {
        try store.applySchemaRules(
            profileID: profile, rules: rules.sorted { $0.key < $1.key }.map {
                SchemaRulesRecord(database: "shop", name: $0.key, kind: "table", rules: $0.value)
            }, scope: nil, history: .init(now: now, readAt: now) { $0.lowercased() == $1.lowercased() ? .none : .rules }
        )
    }

    private func marks(_ store: BerryStore) throws -> [SchemaChangeRecord] { try store.schemaChangeMarks(profileID: profile) }

    @Test func theFirstReadingIsNoChangeAndALaterOneKeepsBothTexts() throws {
        let store = try store()
        try read(["a": "x", "b": "y"], at: t1, in: store)
        #expect(try marks(store).map(\.rulesChanged) == [0])
        #expect(try store.schemaGraphState(profileID: profile)?.rulesFrom == t1)
        let revision = try store.schemaGraphState(profileID: profile)?.revision ?? 0

        try read(["a": "z", "b": "Y"], at: t2, in: store)
        let mark = try #require(try marks(store).first)
        #expect(mark.at == t2 && mark.rulesChanged == 1 && mark.changed == 0)
        let state = try #require(try store.schemaGraphState(profileID: profile))
        #expect(state.rulesFrom == t1 && state.lastChangedAt == t2 && state.revision == revision + 1)
        let id = try #require(mark.id)
        let found = try store.schemaRulesChanges(profileID: profile, changeID: id, limit: 10)
        #expect(found.map(\.object.name) == ["a"])
        let texts = try #require(try store.schemaRulesTexts(ids: found.map(\.id))[found[0].id])
        #expect(texts.before == "x" && texts.after == "z")
        // A text that differs without being a change is stored all the same.
        #expect(try store.schemaRules(profileID: profile, names: ["b"]).map(\.rules) == ["Y"])

        let a = SchemaObjectKey(database: "shop", name: "a", kind: "table")
        let b = SchemaObjectKey(database: "shop", name: "b", kind: "table")
        #expect(try store.schemaChangeMarks(profileID: profile, of: a).map(\.rulesChanged) == [1, 0])
        #expect(try store.schemaChangeMarks(profileID: profile, of: b).map(\.id) == [1])
        #expect(try store.schemaRulesChanges(profileID: profile, changeID: id, of: b, limit: 10).isEmpty)
        try store.recountSchemaChange(id: id, profileID: profile)
        #expect(try marks(store).first?.rulesChanged == 1)
    }

    @Test func aChangeOfTheRulesSaysWhereItWasRead() throws {
        let store = try store()
        try read(["a": "x"], at: t1, in: store)
        try store.applySchemaRules(
            profileID: profile, rules: [SchemaRulesRecord(database: "shop", name: "a", kind: "table", rules: "z")],
            scope: PassScope(selectedSchemas: nil, place: "here"), history: .init(now: t2, readAt: t2) { _, _ in .rules }
        )
        #expect(try marks(store).map(\.place) == ["here", nil])
    }

    /// A table that got a column and another key rule in one migration.
    @Test func rulesThatChangeWithTheDefinitionAreComparedWithThoseBefore() throws {
        let store = try store()
        func write(_ hash: String, at now: Date) throws -> Int64? {
            let detail = SchemaDetailWrite(
                database: "shop", name: "a", kind: "table", fingerprint: hash, definitionHash: hash, definition: hash,
                columnText: "", indexText: ""
            )
            return try store.applySchemaDetails(profileID: profile, details: [detail], now: now, changeID: nil).changeID
        }
        _ = try write("1", at: t1)
        try read(["a": "x"], at: t1, in: store)
        let change = try #require(try write("2", at: t2))
        #expect(try store.schemaRules(profileID: profile).isEmpty)
        #expect(try store.schemaObjectsByRules(profileID: profile).allSatisfy { !$0.hasRules })
        try read(["a": "z"], at: t2, in: store)
        // The change counts the table as changed already, and lists both.
        #expect(try marks(store).map(\.id) == [change, 1] && marks(store).first?.rulesChanged == 0)
        #expect(try store.schemaRulesChanges(profileID: profile, changeID: change, limit: 10).map(\.object.name) == ["a"])
        // Read again without a change: they are those of this version now.
        _ = try write("3", at: t3)
        try read(["a": "z"], at: t3, in: store)
        #expect(try store.schemaRules(profileID: profile).map(\.rules) == ["z"])
        #expect(try marks(store).map(\.rulesChanged) == [0, 0, 0])
    }

    /// A reading that was stopped is taken up by the next pass.
    @Test func rulesReadLaterBelongToTheChangeThatIsStillOpen() throws {
        let store = try store()
        try read(["a": "x", "b": "y"], at: t1, in: store)
        try store.updateSchemaGraphState(profileID: profile) { $0.rulesCheckedAt = t1 }
        try list(["a", "b", "c"], at: t2, in: store)
        func readLate(_ rules: String, openSince: Date?) throws {
            try store.applySchemaRules(
                profileID: profile, rules: [SchemaRulesRecord(database: "shop", name: "a", kind: "table", rules: rules)], scope: nil,
                history: .init(now: t3, readAt: t3, openSince: openSince) { _, _ in .rules }
            )
        }
        try readLate("z", openSince: t2)
        #expect(try marks(store).map(\.at) == [t2, t1])
        let mark = try #require(try marks(store).first)
        #expect(mark.rulesChanged == 1 && mark.previousCheckAt == t1 && mark.finishedAt == t3)
        #expect(try store.schemaGraphState(profileID: profile)?.lastChangedAt == t2)
        // Nothing was left open: the change is one of this pass.
        try readLate("w", openSince: nil)
        #expect(try marks(store).map(\.at) == [t3, t2, t1])
    }

    /// Another window can have recorded one for where it leads meanwhile.
    @Test func rulesReadLaterBelongToAChangeOfTheirPlace() throws {
        let store = try store()
        try read(["a": "x", "b": "y"], at: t1, in: store)
        for (names, place, time) in [(["a", "b", "c"], "here", t2), (["a", "b", "c", "d"], "there", t3)] {
            let objects = names.map { SchemaListedObject(database: "shop", name: $0, kind: "table", fingerprint: "f") }
            _ = try store.applySchemaListing(
                profileID: profile, objects: objects, relations: [], now: time, scope: PassScope(selectedSchemas: nil, place: place)
            )
        }
        #expect(try marks(store).map(\.place) == ["there", "here", nil])
        let later = t3.addingTimeInterval(1_000)
        try store.applySchemaRules(
            profileID: profile, rules: [SchemaRulesRecord(database: "shop", name: "a", kind: "table", rules: "z")],
            scope: PassScope(selectedSchemas: nil, place: "here"),
            history: .init(now: later, readAt: later, openSince: t2) { _, _ in .rules }
        )
        #expect(try marks(store).map(\.rulesChanged) == [0, 1, 0])
    }

    @Test func theStatementsOfAPeriodAreReadFromTheirIndex() throws {
        let store = try BerryStore(path: ":memory:")
        let plan = try store.read { db in
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + BerryStore.statementsSQL, arguments: StatementArguments(Array(repeating: 1, count: 4))
            ).map { $0["detail"] as String }
        }
        let search = "SEARCH query_history USING INDEX query_history_period (profileID=? AND startedAt<?)"
        #expect(plan.contains { $0.contains(search) }, "\(plan)")
    }

    @Test func rulesOfOldChangesAreForgottenWithTheirChange() throws {
        let store = try store()
        try read(["a": "1", "b": "1"], at: t1, in: store)
        try read(["a": "2", "b": "2"], at: t2, in: store)
        try read(["a": "3"], at: t3, in: store)
        func count() throws -> Int {
            try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM schema_rules_change") ?? 0 }
        }
        #expect(try count() == 3)
        try store.pruneSchemaHistory(profileID: profile, olderThan: .distantPast, keepingAtMost: 2)
        #expect(try count() == 2)
        try store.pruneSchemaHistory(profileID: profile, olderThan: t3, keepingAtMost: 100)
        #expect(try count() == 1)
        #expect(try marks(store).map(\.at) == [t3, t1])
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["other"], now: t3)
        #expect(try count() == 0)
    }

    @Test func aHistoryOfRelease122IsKeptAndGetsItsRulesWithoutAChange() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v38-file-bookmarks")
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO schema_change (profileID, at, added) VALUES (?, ?, 1)", arguments: [profile, t1]
            )
            try db.execute(sql: """
                INSERT INTO schema_object (profileID, database, name, kind, fingerprint, searchName, firstSeen, changeID)
                VALUES (?, 'shop', 'a', 'table', 'f', 'a', ?, 1)
                """, arguments: [profile, t1])
            try db.execute(
                sql: "INSERT INTO schema_graph_state (profileID, lastCheckedAt, objectCount, detailedCount) VALUES (?, ?, 1, 1)",
                arguments: [profile, t1]
            )
        }
        try BerryStore.migrator.migrate(queue)
        let store = try BerryStore(path: ":memory:")
        try queue.backup(to: try #require(store.dbQueue))
        #expect(try marks(store).map(\.rulesChanged) == [0])
        #expect(try store.schemaGraphState(profileID: profile)?.rulesFrom == nil)
        try read(["a": "x"], at: t2, in: store)
        #expect(try marks(store).map(\.at) == [t1])
        #expect(try store.schemaGraphState(profileID: profile)?.rulesFrom == t2)
    }

    /// Each statement stays on the index it names, also on SQLite 3.43.
    @Test func theEntriesOfAChangeAreReadFromTheirIndex() throws {
        let store = try store()
        for (ofOne, index) in [(false, "schema_rules_change_entries"), (true, "schema_rules_change_object")] {
            let plan = try store.read { db in
                let count = ofOne ? 7 : 4
                return try Row.fetchAll(
                    db, sql: "EXPLAIN QUERY PLAN " + BerryStore.rulesChangesSQL(ofOne: ofOne),
                    arguments: StatementArguments(Array(repeating: 1, count: count))
                ).map { $0["detail"] as String }
            }
            #expect(plan.contains { $0.contains("SEARCH") && $0.contains(index) } && !plan.contains { $0.contains("TEMP B-TREE") }, "\(plan)")
        }
    }
}
