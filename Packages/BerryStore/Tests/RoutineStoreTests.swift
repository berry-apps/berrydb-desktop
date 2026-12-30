import CryptoKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Routines with their versions")
struct RoutineStoreTests {
    private let profile = UUID()
    private let key = SymmetricKey(size: .bits256)
    private let total = SchemaRoutineKey(database: "shop", name: "total", kind: "procedure")
    private let close = SchemaRoutineKey(database: "shop", name: "close", kind: "procedure")
    /// The rules that mask the texts in most of these tests.
    private let mask = 3

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func connection() -> ConnectionProfile {
        ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: "db.example", database: "shop")
    }

    private func makeStore(at path: String = ":memory:") throws -> BerryStore {
        let store = try BerryStore(path: path)
        try store.save(connection(), key: key)
        try check(store, at: day(0))
        return store
    }

    /// What a pass over the tables leaves that found nothing new.
    private func check(_ store: BerryStore, at date: Date) throws {
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = date }
    }

    /// What the server has: the text, or why there is none.
    private struct Source {
        var mark: String? = "1"
        var facts = "{}"
        var text: String?
        var gap: String?
        var isRebuilt = false
    }

    @discardableResult
    private func list(
        _ routines: [SchemaRoutineKey: Source], isWhole: Bool = true, gaps: String? = nil, place: String = "db.example", at date: Date,
        in store: BerryStore
    ) throws -> Set<SchemaRoutineKey> {
        let entries = routines.map { (key: $0.key, mark: $0.value.mark, maskedFacts: $0.value.facts, isRebuilt: $0.value.isRebuilt) }
        return Set(try store.applyRoutineListing(
            profileID: profile, entries: entries, isWhole: isWhole, listGaps: gaps, place: place, scope: nil, now: date
        ))
    }

    /// A pass over the routines, right after one over the tables. Returns
    /// those whose text it was asked to read.
    @discardableResult
    private func pass(
        _ routines: [SchemaRoutineKey: Source], isWhole: Bool = true, gaps: String? = nil, place: String = "db.example", mask: Int = 3,
        at date: Date, in store: BerryStore
    ) throws -> Set<SchemaRoutineKey> {
        try check(store, at: date)
        let asked = try list(routines, isWhole: isWhole, gaps: gaps, place: place, at: date, in: store)
        var changeID: Int64?
        try store.applyRoutineTexts(
            profileID: profile, asked.compactMap { key in
                routines[key].map {
                    RoutineTextWrite(
                        key: key, mark: $0.mark, maskedFacts: $0.facts, maskedText: $0.text, gap: $0.gap, maskVersion: mask
                    )
                }
            }, scope: nil, now: date, changeID: &changeID
        )
        return asked
    }

    private func current(_ key: SchemaRoutineKey, in store: BerryStore) throws -> SchemaRoutineRecord {
        try #require(try store.currentRoutines(profileID: profile).first { $0.key == key })
    }

    private func text(_ key: SchemaRoutineKey, in store: BerryStore) throws -> String? {
        let id = try #require(try current(key, in: store).id)
        return try store.routineTexts(ids: [id])[id]
    }

    private func marks(_ store: BerryStore) throws -> [SchemaChangeRecord] { try store.schemaChangeMarks(profileID: profile) }

    /// Added, changed and removed, newest first.
    private func counts(_ store: BerryStore) throws -> [[Int]] {
        try marks(store).map { [$0.routinesAdded, $0.routinesChanged, $0.routinesRemoved] }
    }

    private func count(_ table: String, where condition: String = "1", in store: BerryStore) throws -> Int {
        try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table) WHERE \(condition)") ?? 0 }
    }

    private func temporaryPath() -> String { NSTemporaryDirectory() + "berry-routines-\(UUID().uuidString).sqlite" }

    private func removeStore(at path: String) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
    }

    // MARK: Versions

    @Test func theFirstReadingIsNoChange() throws {
        let store = try makeStore()
        let asked = try pass([total: Source(text: "BEGIN END"), close: Source(gap: "encrypted")], at: day(1), in: store)
        #expect(asked == [total, close])
        #expect(try marks(store).isEmpty)
        let state = try #require(try store.schemaGraphState(profileID: profile))
        #expect(state.routinesFrom == day(1) && state.routinesCheckedAt == day(1))

        let read = try current(total, in: store)
        #expect(read.mark == "1" && read.gap == nil && read.maskVersion == mask && read.textReadAt == day(1) && read.previousID == nil)
        #expect(read.text == nil, "a list leaves the texts out")
        #expect(try text(total, in: store) == "BEGIN END")
        #expect(try current(close, in: store).gap == "encrypted")
        #expect(try current(close, in: store).textReadAt == nil)
        // The text that was never given is asked for again.
        #expect(try list([total: Source(), close: Source()], at: day(2), in: store) == [close])
        #expect(try count("schema_routine", where: "typeof(text) = 'blob'", in: store) == 1)
    }

    @Test func anotherTextIsANewVersion() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one"), close: Source(text: "x")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two"), close: Source(text: "x")], at: day(2), in: store)
        #expect(try counts(store) == [[0, 1, 0]])
        let versions = try store.routineVersions(profileID: profile, of: total)
        #expect(versions.map(\.text) == ["two", "one"])
        #expect(versions.map(\.removedAt) == [nil, day(2)])
        #expect(versions.first?.previousID == versions.last?.id)

        let changeID = try #require(try marks(store).first?.id)
        let changed = try store.routineChanges(profileID: profile, changeID: changeID)
        #expect(changed.map { $0.before?.text } == ["one"] && changed.map { $0.after?.text } == ["two"])

        // One goes and another one comes.
        let extra = SchemaRoutineKey(database: "shop", name: "extra", kind: "function")
        try pass([close: Source(text: "x"), extra: Source(text: "new")], at: day(3), in: store)
        #expect(try counts(store) == [[1, 0, 1], [0, 1, 0]])
        let lastID = try #require(try marks(store).first?.id)
        let last = try store.routineChanges(profileID: profile, changeID: lastID)
        #expect(last.map { $0.before?.key } == [nil, total] && last.map { $0.after?.key } == [extra, nil])
        #expect(try marks(store).map(\.routineCount) == [2, 1] && marks(store).map(\.itemCount) == [0, 0])
    }

    /// The right to read it was taken back.
    @Test func aTextThatCannotBeReadAnyMoreIsKept() throws {
        let store = try makeStore()
        try pass([total: Source(facts: "a", text: "one")], at: day(1), in: store)
        let id = try current(total, in: store).id
        // Without the right the server tells less about it as well.
        try pass([total: Source(mark: nil, facts: "b", gap: "missingRight")], at: day(2), in: store)
        let kept = try current(total, in: store)
        #expect(kept.id == id && kept.gap == "missingRight" && kept.textReadAt == day(1) && kept.facts == "a" && kept.mark == "1")
        #expect(try text(total, in: store) == "one")
        #expect(try marks(store).isEmpty)

        let asked = try pass([total: Source(facts: "a", text: "one")], at: day(3), in: store)
        #expect(asked == [total], "a text with a reason is asked for again")
        #expect(try current(total, in: store).gap == nil)
        #expect(try marks(store).isEmpty)
    }

    /// Whatever the reason is now, the text that was read stays, and the
    /// server is asked again.
    @Test(arguments: [#"{"locked":{}}"#, #"{"notSupported":{}}"#])
    func anEarlierTextStaysBehindAReason(gap: String) throws {
        let store = try makeStore()
        try pass([total: Source(text: "one"), close: Source(gap: gap)], at: day(1), in: store)
        try store.applyRoutineUses(profileID: profile, [uses(total, of: "orders", in: store)], version: 1)
        for number in [2.0, 3] {
            let asked = try pass([total: Source(mark: "2", gap: gap), close: Source(gap: gap)], at: day(number), in: store)
            #expect(asked == [total, close])
            let kept = try current(total, in: store)
            #expect(kept.gap == gap && kept.mark == "1" && kept.textReadAt == day(1) && kept.usesVersion == 1)
            #expect(try text(total, in: store) == "one")
        }
        #expect(try marks(store).isEmpty)
        try pass([total: Source(mark: "2", text: "two"), close: Source(text: "x")], at: day(4), in: store)
        #expect(try current(total, in: store).gap == nil && text(total, in: store) == "two" && text(close, in: store) == "x")
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.text) == ["two", "one"])
    }

    /// A server that gives no text is asked in each pass, and the row is not
    /// written for the same answer.
    @Test func theSameAnswerWithoutATextWritesNothing() throws {
        let store = try makeStore()
        try pass([close: Source(gap: "encrypted")], at: day(1), in: store)
        try store.executeForTesting("""
            CREATE TEMP TRIGGER no_update BEFORE UPDATE ON main.schema_routine
            BEGIN SELECT RAISE(ABORT, 'written'); END
            """)
        #expect(try pass([close: Source(gap: "encrypted")], at: day(2), in: store) == [close])
        #expect(throws: DatabaseError.self) { try pass([close: Source(gap: "missingRight")], at: day(3), in: store) }
    }

    /// The right to see twelve triggers is taken back and given again.
    /// Nothing was removed on the server or added there.
    @Test func aChangeKeepsWhatTheListCouldNotSee() throws {
        let store = try makeStore()
        let triggers = (0..<12).map {
            SchemaRoutineKey(database: "shop", name: "t\($0)", kind: "trigger", onDatabase: "shop", onTable: "orders")
        }
        let all = Dictionary(uniqueKeysWithValues: (triggers + [total]).map { ($0, Source(text: "x")) })
        try pass(all, at: day(1), in: store)
        try pass([total: Source(text: "x")], gaps: "[missingRight]", at: day(5), in: store)
        #expect(try store.schemaGraphState(profileID: profile)?.routineListGaps == "[missingRight]")
        // It says nothing about the one before it.
        try pass([total: Source(text: "x")], isWhole: false, at: day(6), in: store)
        try pass(all, at: day(10), in: store)
        #expect(try counts(store) == [[12, 0, 0], [0, 0, 12]])
        #expect(try marks(store).map(\.routineListGaps) == ["[missingRight]", "[missingRight]"])
        #expect(try store.schemaGraphState(profileID: profile)?.routineListGaps == nil)

        // Both lists were complete now.
        try pass([:], at: day(11), in: store)
        let last = try #require(try marks(store).first)
        #expect(last.routinesRemoved == 13 && last.routineListGaps == nil)
    }

    /// Marks of two servers can be the same by chance.
    @Test func anotherPlaceIsReadAnew() throws {
        let store = try makeStore()
        let both = [total: Source(text: "staging"), close: Source(text: "same")]
        try pass(both, at: day(1), in: store)
        #expect(try list(both, isWhole: false, place: "other.example", at: day(2), in: store) == [total, close])
        #expect(try text(total, in: store) == nil, "it is the text of the other place")
        // The pass ended before it read a text.
        let there = [total: Source(text: "production"), close: Source(text: "same")]
        #expect(try pass(there, place: "other.example", at: day(3), in: store) == [total, close])
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.text) == ["production", "staging"])
        #expect(try store.routineVersions(profileID: profile, of: close).map(\.text) == ["same"])
        #expect(try pass(there, place: "other.example", at: day(4), in: store).isEmpty)

        // A text that this place does not give is not shown for it.
        let locked = [total: Source(gap: "locked"), close: Source(text: "same")]
        #expect(try pass(locked, place: "third.example", at: day(5), in: store) == [total, close])
        #expect(try current(total, in: store).gap == "locked" && text(total, in: store) == nil)
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.text) == [nil, "production", "staging"])
        try pass(locked, place: "third.example", at: day(6), in: store)
        #expect(try store.routineVersions(profileID: profile, of: total).count == 3)
    }

    /// Two running apps do not wait for each other.
    @Test func aPassThatWasOvertakenWritesNothing() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one"), close: Source(text: "x")], at: day(2), in: store)
        let earlier = day(2).addingTimeInterval(-300)
        #expect(try list([total: Source(mark: "0")], at: earlier, in: store).isEmpty)
        var changeID: Int64?
        let write = RoutineTextWrite(key: total, mark: "0", maskedFacts: "{}", maskedText: "zero", maskVersion: mask)
        try store.applyRoutineTexts(profileID: profile, [write], scope: nil, now: earlier, changeID: &changeID)
        #expect(try store.currentRoutines(profileID: profile).map(\.removedAt) == [nil, nil] && marks(store).isEmpty)
        #expect(try text(total, in: store) == "one" && changeID == nil)
        #expect(try store.schemaGraphState(profileID: profile)?.routinesCheckedAt == day(2))
        try store.recordFullRoutineReading(profileID: profile, startedAt: earlier)
        #expect(try store.schemaGraphState(profileID: profile)?.routinesReadInFullAt == nil)
        try store.recordFullRoutineReading(profileID: profile, startedAt: day(2))
        #expect(try store.schemaGraphState(profileID: profile)?.routinesReadInFullAt == day(2))

        // The clock was years ahead once.
        try store.updateSchemaGraphState(profileID: profile) { $0.routinesCheckedAt = day(3_000) }
        try pass([total: Source(text: "one")], at: day(3), in: store)
        #expect(try counts(store) == [[0, 0, 1]])
    }

    @Test func aListThatIsNotWholeRemovesNothing() throws {
        let store = try makeStore()
        // Without a whole list nobody knows what is new.
        try pass([total: Source(text: "one")], isWhole: false, at: day(1), in: store)
        try pass([total: Source(text: "one"), close: Source(text: "x")], at: day(2), in: store)
        #expect(try marks(store).isEmpty)
        #expect(try store.schemaGraphState(profileID: profile)?.routinesFrom == day(1))

        try pass([total: Source(text: "one")], isWhole: false, at: day(3), in: store)
        #expect(try store.currentRoutines(profileID: profile).count == 2 && marks(store).isEmpty)
        #expect(try store.schemaGraphState(profileID: profile)?.routinesCheckedAt == day(2))
        try pass([total: Source(text: "one")], at: day(4), in: store)
        #expect(try counts(store) == [[0, 0, 1]])
    }

    @Test func aFactAloneIsAChange() throws {
        let store = try makeStore()
        try pass([total: Source(facts: "a", text: "one")], at: day(1), in: store)
        // The mark can stay, as when only a trigger is turned off.
        let asked = try pass([total: Source(facts: "b", text: "one")], at: day(2), in: store)
        #expect(asked == [total])
        #expect(try counts(store) == [[0, 1, 0]])
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.facts) == ["b", "a"])
        // The new version does not need the one before for its text.
        try store.executeForTesting("DELETE FROM schema_routine WHERE removedAt IS NOT NULL")
        #expect(try text(total, in: store) == "one")
        let changeID = try #require(try marks(store).first?.id)
        let changed = try #require(try store.routineChanges(profileID: profile, changeID: changeID).first)
        #expect(changed.before == nil && changed.after?.previousID != nil)
    }

    // MARK: History

    /// One of thousands is looked up by its name, and only its own changes
    /// are counted.
    @Test func theChangesOfOneRoutineAreItsOwn() throws {
        let store = try makeStore()
        let first = SchemaRoutineKey(database: "shop", name: "audit", kind: "trigger", onDatabase: "shop", onTable: "orders")
        let second = SchemaRoutineKey(database: "shop", name: "audit", kind: "trigger", onDatabase: "shop", onTable: "lines")
        try pass([total: Source(text: "one"), first: Source(text: "x")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two"), first: Source(text: "x")], at: day(2), in: store)
        try pass([total: Source(mark: "2", text: "two"), first: Source(text: "x"), second: Source(text: "y")], at: day(3), in: store)
        try pass([second: Source(mark: "2", text: "z")], gaps: "[missingRight]", at: day(4), in: store)

        func counts(of key: SchemaRoutineKey) throws -> [[Int]] {
            try store.routineChangeMarks(profileID: profile, of: key).map { [$0.routinesAdded, $0.routinesChanged, $0.routinesRemoved] }
        }
        #expect(try counts(of: total) == [[0, 0, 1], [0, 1, 0]])
        #expect(try counts(of: first) == [[0, 0, 1]])
        #expect(try counts(of: second) == [[0, 1, 0], [1, 0, 0]])
        #expect(try counts(of: close).isEmpty)
        let all = try marks(store)
        let own = try store.routineChangeMarks(profileID: profile, of: total)
        #expect(own.map(\.id) == [all.first?.id, all.last?.id] && own.map(\.at) == [day(4), day(2)])
        #expect(own.first?.routineListGaps == "[missingRight]" && own.allSatisfy { $0.itemCount == 0 })

        let lastID = try #require(all.first?.id)
        let ofOne = try store.routineChanges(profileID: profile, changeID: lastID, of: second)
        #expect(ofOne.map { $0.after?.key } == [second] && ofOne.map { $0.before?.text } == ["y"])
        #expect(try store.routineChanges(profileID: profile, changeID: lastID, of: close).isEmpty)
    }

    /// A list of thousands does not carry their texts.
    @Test func aChangeIsListedWithoutItsTexts() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one"), close: Source(text: "x")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two")], at: day(2), in: store)
        let changeID = try #require(try marks(store).first?.id)
        let listed = try store.routineChanges(profileID: profile, changeID: changeID, withTexts: false)
        #expect(listed.map { $0.before?.key } == [total, close] && listed.map { $0.after?.key } == [total, nil])
        #expect(listed.allSatisfy { $0.before?.text == nil && $0.after?.text == nil })
        let ids = listed.compactMap { $0.before?.id } + listed.compactMap { $0.after?.id }
        #expect(try Set(store.routineTexts(ids: ids).values) == ["one", "x", "two"])
    }

    @Test func everyRecordedRoutineIsNamedOnce() throws {
        let store = try makeStore()
        let trigger = SchemaRoutineKey(database: "shop", name: "audit", kind: "trigger", onDatabase: "shop", onTable: "orders")
        #expect(try store.recordedRoutines(profileID: profile).isEmpty)
        try pass([total: Source(text: "one"), close: Source(text: "x")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two"), trigger: Source(text: "y")], at: day(2), in: store)
        #expect(try store.recordedRoutines(profileID: profile) == [trigger, close, total])
        #expect(try store.recordedRoutines(profileID: UUID()).isEmpty)
    }

    @Test func theHistoryOfOneRoutineIsReadFromAnIndex() throws {
        let store = try makeStore()
        let plan = try store.read { db in
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + BerryStore.changeMarksOfOneRoutineSQL, arguments: [profile, "shop", "total", "procedure", "", ""]
            ).map { $0["detail"] as String }.joined(separator: "\n")
        }
        #expect(plan.contains("schema_routine_name (profileID=? AND name=?)"), "\(plan)")
        #expect(plan.contains("INTEGER PRIMARY KEY (rowid=?)") && !plan.contains("SCAN schema"), "\(plan)")
    }

    /// The same names on another server are no changes there.
    @Test func aChangeAfterAnotherPlaceIsNamed() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two")], at: day(2), in: store)
        #expect(try marks(store).map(\.isAfterMove) == [false])
        try pass([close: Source(text: "x")], place: "other.example", at: day(3), in: store)
        try pass([close: Source(mark: "2", text: "y")], place: "other.example", at: day(4), in: store)
        #expect(try marks(store).map(\.isAfterMove) == [false, true, false])
        #expect(try store.routineChangeMarks(profileID: profile, of: total).map(\.isAfterMove) == [true, false])

        // It is still told when nothing before it is left.
        try store.executeForTesting("DELETE FROM schema_change WHERE at < ?", arguments: [day(3)])
        #expect(try marks(store).map(\.isAfterMove) == [false, true])
    }

    /// Thousands of texts take longer than one reading.
    @Test func aTextOfAnotherPlaceThatIsReadLaterIsNamed() throws {
        let store = try makeStore(), other = "other.example", same = Source(text: "same")
        try pass([total: Source(text: "staging"), close: same], at: day(1), in: store)
        try check(store, at: day(2))
        try list([total: Source(), close: Source()], place: other, at: day(2), in: store)
        #expect(try marks(store).isEmpty)
        try pass([total: Source(text: "production"), close: same], place: other, at: day(3), in: store)
        #expect(try marks(store).map(\.isAfterMove) == [true])
        #expect(try store.routineChangeMarks(profileID: profile, of: total).map(\.isAfterMove) == [true])
        // Both are read here now.
        try pass([total: Source(mark: "2", text: "v2"), close: Source(mark: "2", text: "v2")], place: other, at: day(4), in: store)
        #expect(try marks(store).map(\.isAfterMove) == [false, true])
    }

    /// There is no text by which the two places could be told apart.
    @Test func aFactOfAnotherPlaceIsNamedWithoutAText() throws {
        let store = try makeStore(), other = "other.example"
        func source(_ facts: String) -> Source { Source(facts: facts, gap: "encrypted") }
        try pass([total: source("a"), close: source("a")], at: day(1), in: store)
        try pass([total: source("b"), close: source("a")], place: other, at: day(2), in: store)
        #expect(try marks(store).map(\.isAfterMove) == [true])
        try pass([total: source("b"), close: source("b")], place: other, at: day(3), in: store)
        #expect(try marks(store).map(\.isAfterMove) == [false, true], "it was the same in both places")
    }

    @Test func aListThatIsWholeLaterIsStillTheFirstOfAnotherPlace() throws {
        let store = try makeStore(), other = "other.example"
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try check(store, at: day(2))
        try list([total: Source()], isWhole: false, place: other, at: day(2), in: store)
        #expect(try marks(store).isEmpty)
        try pass([close: Source(text: "x")], place: other, at: day(3), in: store)
        #expect(try counts(store) == [[1, 0, 1]] && marks(store).map(\.isAfterMove) == [true])
        try pass([:], place: other, at: day(4), in: store)
        #expect(try marks(store).map(\.isAfterMove) == [false, true])
    }

    /// What was listed there alone is not removed here.
    @Test func aListThatWasCutShortInAnotherPlaceIsNamed() throws {
        let store = try makeStore(), other = "other.example"
        try list([total: Source()], isWhole: false, at: day(1), in: store)
        try pass([close: Source(text: "x")], place: other, at: day(2), in: store)
        #expect(try marks(store).map(\.isAfterMove) == [true])
        try check(store, at: day(3))
        try list([close: Source(), total: Source()], isWhole: false, at: day(3), in: store)
        try pass([close: Source(text: "x")], place: other, at: day(4), in: store)
        #expect(try marks(store).first?.routinesRemoved == 1 && marks(store).first?.isAfterMove == true)
    }

    @Test func aChangeOfTablesAfterAnotherPlaceIsNamed() throws {
        let store = try makeStore()
        func tables(_ names: [String], at place: String, _ date: Date) throws {
            _ = try store.applySchemaListing(
                profileID: profile, objects: names.map { SchemaListedObject(database: "shop", name: $0, kind: "table", fingerprint: nil) },
                relations: nil, now: date, scope: PassScope(selectedSchemas: nil, place: place)
            )
        }
        try tables(["orders"], at: "db.example", day(1))
        try tables(["orders", "bills"], at: "db.example", day(2))
        try tables(["orders"], at: "other.example", day(3))
        try tables([], at: "other.example", day(4))
        #expect(try marks(store).map(\.isAfterMove) == [false, true, false, false])
        let bills = SchemaObjectKey(database: "shop", name: "bills", kind: "table")
        #expect(try store.schemaChangeMarks(profileID: profile, of: bills).map(\.isAfterMove) == [true, false])
    }

    @Test func aFormerNameIsOneThatIsNotThereAnyMore() throws {
        let store = try makeStore()
        func objects(_ names: [String], at date: Date) throws {
            _ = try store.applySchemaListing(
                profileID: profile, objects: names.map { SchemaListedObject(database: "shop", name: $0, kind: "table", fingerprint: nil) },
                relations: [], now: date
            )
        }
        try objects(["orders", "items"], at: day(1))
        try pass([total: Source(text: "one"), close: Source(text: "x")], at: day(1), in: store)
        #expect(try store.formerNames(profileID: profile).objects.isEmpty && store.formerNames(profileID: profile).routines.isEmpty)
        try objects(["orders"], at: day(2))
        try pass([total: Source(mark: "2", text: "two")], at: day(2), in: store)
        let former = try store.formerNames(profileID: profile)
        #expect(former.objects.map(\.name) == ["items"] && former.objects.map(\.database) == ["shop"])
        #expect(former.routines == [close], "another text of `total` has closed a version too")
        try objects(["orders", "items"], at: day(3))
        #expect(try store.formerNames(profileID: profile).objects.isEmpty)
    }

    /// Of a routine without a text the facts are all there is.
    @Test func aFactOfAnEncryptedRoutineIsAChange() throws {
        let store = try makeStore()
        try pass([total: Source(facts: "a", gap: "encrypted")], at: day(1), in: store)
        try pass([total: Source(facts: "b", gap: "encrypted")], at: day(2), in: store)
        #expect(try counts(store) == [[0, 1, 0]])
        #expect(try current(total, in: store).gap == "encrypted")
    }

    @Test func aNewMarkAloneIsNoChange() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], at: day(1), in: store)
        let id = try current(total, in: store).id
        #expect(try pass([total: Source(mark: "2", text: "one")], at: day(2), in: store) == [total])
        let now = try current(total, in: store)
        #expect(now.id == id && now.mark == "2" && now.textReadAt == day(2) && now.firstSeen == day(1))
        #expect(try marks(store).isEmpty)
        #expect(try pass([total: Source(mark: "2", text: "one")], at: day(3), in: store).isEmpty)
        // A server without marks is asked each time.
        #expect(try pass([total: Source(mark: nil, text: "one")], at: day(4), in: store) == [total])
        #expect(try pass([total: Source(mark: nil, text: "one")], at: day(5), in: store) == [total])
        #expect(try marks(store).isEmpty)
    }

    /// Every routine has a new mark then, and the text it had.
    @Test func aRestoredServerIsNoChange() throws {
        let store = try makeStore()
        let keys = (0..<50).map { SchemaRoutineKey(database: "shop", name: "r\($0)", kind: "function") }
        func server(_ mark: String) -> [SchemaRoutineKey: Source] {
            Dictionary(uniqueKeysWithValues: keys.map { ($0, Source(mark: mark + $0.name, text: "text of \($0.name)")) })
        }
        try pass(server("a"), at: day(1), in: store)
        #expect(try pass(server("b"), at: day(2), in: store).count == 50)
        #expect(try marks(store).isEmpty)
        #expect(try count("schema_routine", in: store) == 50)
    }

    /// The server writes such a text anew each time, with the names of now,
    /// and gives it no new mark.
    @Test func aRenamedTableIsReadInAStandardBody() throws {
        let store = try makeStore()
        try pass([total: Source(text: "SELECT 1 FROM orders", isRebuilt: true)], at: day(1), in: store)
        let asked = try pass([total: Source(text: "SELECT 1 FROM purchases", isRebuilt: true)], at: day(2), in: store)
        #expect(asked == [total])
        #expect(try text(total, in: store) == "SELECT 1 FROM purchases")
        #expect(try counts(store) == [[0, 1, 0]])
    }

    @Test func namesThatAreEmptyAreOneKey() throws {
        let store = try makeStore()
        let trigger = SchemaRoutineKey(name: "audit", kind: "trigger", onTable: "orders")
        #expect(SchemaRoutineKey(database: "", name: "audit", kind: "trigger", onDatabase: "", onTable: "orders") == trigger)
        let other = SchemaRoutineKey(name: "audit", kind: "trigger", onTable: "lines")
        try pass([trigger: Source(text: "a"), other: Source(text: "b")], at: day(1), in: store)
        #expect(try pass([trigger: Source(text: "a"), other: Source(text: "b")], at: day(2), in: store).isEmpty)
        #expect(Set(try store.currentRoutines(profileID: profile).map(\.key)) == [trigger, other])
    }

    // MARK: The list of changes

    /// The list shows no change that is later than the last check.
    @Test func aChangeOfRoutinesIsListedAtOnce() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try check(store, at: day(2))
        // The routines are read a while after the tables.
        let later = day(2).addingTimeInterval(90)
        try list([total: Source(mark: "2")], at: later, in: store)
        var changeID: Int64?
        let write = RoutineTextWrite(key: total, mark: "2", maskedFacts: "{}", maskedText: "two", maskVersion: mask)
        try store.applyRoutineTexts(profileID: profile, [write], scope: nil, now: later, changeID: &changeID)
        let state = try #require(try store.schemaGraphState(profileID: profile))
        let listed = try store.schemaChanges(profileID: profile, afterID: nil, since: nil, through: state.lastCheckedAt, limit: 10)
        #expect(listed.map(\.id) == [changeID] && changeID != nil)
        #expect(listed.first?.at == day(2) && listed.first?.finishedAt == later && listed.first?.previousCheckAt == nil)
        #expect(listed.first?.place == connection().placeFingerprint(database: "shop"))
        #expect(state.lastChangedAt == day(2))

        // Another pass before the next check of the tables is a change of its own.
        let last = later.addingTimeInterval(90)
        try list([:], at: last, in: store)
        #expect(try counts(store) == [[0, 0, 1], [0, 1, 0]])
    }

    /// The tables and the routines of one pass are one change, and the parts
    /// of a pass share it.
    @Test func aPassMakesOneChange() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one"), close: Source(text: "x")], at: day(1), in: store)
        let orders = SchemaListedObject(database: "shop", name: "orders", kind: "table", fingerprint: "1")
        let outcome = try store.applySchemaListing(profileID: profile, objects: [orders], relations: [], now: day(2))
        try check(store, at: day(2))
        let extra = SchemaRoutineKey(database: "shop", name: "extra", kind: "function")
        try list([total: Source(mark: "2"), close: Source(mark: "2"), extra: Source()], at: day(2), in: store)
        var changeID: Int64?
        for (key, text) in [(total, "two"), (close, "y")] {
            let write = RoutineTextWrite(key: key, mark: "2", maskedFacts: "{}", maskedText: text, maskVersion: mask)
            try store.applyRoutineTexts(profileID: profile, [write], scope: nil, now: day(2), changeID: &changeID)
        }
        #expect(changeID == outcome.changeID)
        #expect(try counts(store) == [[1, 2, 0]])
    }

    @Test func aNarrowedScopeCountsRoutinesAgain() throws {
        let store = try makeStore()
        let archive = SchemaRoutineKey(database: "archive", name: "total", kind: "procedure")
        try pass([total: Source(text: "one"), archive: Source(text: "one")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two"), archive: Source(mark: "2", text: "two")], at: day(2), in: store)
        #expect(try counts(store) == [[0, 2, 0]])
        try store.applyRoutineUses(profileID: profile, [uses(archive, of: "orders", in: store)], version: 1)

        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop"], now: day(3))
        #expect(try store.routineVersions(profileID: profile, of: archive).isEmpty)
        #expect(try count("schema_routine_use", in: store) == 0)
        #expect(try store.routineVersions(profileID: profile, of: total).count == 2)
        #expect(try counts(store) == [[0, 1, 0]])
        try pass([total: Source(mark: "2", text: "two")], at: day(4), in: store)
        #expect(try counts(store) == [[0, 1, 0]], "what is out of the scope was not removed")
    }

    /// The scope can be narrowed without the routines. They go with the next
    /// list, also one that is cut short.
    @Test(arguments: [true, false])
    func whatIsOutOfTheScopeWasNotRemoved(isWhole: Bool) throws {
        let store = try makeStore()
        let archive = SchemaRoutineKey(database: "archive", name: "total", kind: "procedure")
        try pass([total: Source(text: "one"), archive: Source(text: "one")], at: day(1), in: store)
        try store.executeForTesting(#"UPDATE schema_graph_state SET selectedSchemas = '["shop"]'"#)
        try pass([total: Source(text: "one")], isWhole: isWhole, at: day(2), in: store)
        #expect(try store.routineVersions(profileID: profile, of: archive).isEmpty)
        #expect(try marks(store).isEmpty && store.currentRoutines(profileID: profile).map(\.key) == [total])
    }

    /// They were there before, and only the reading of them is new.
    @Test func routinesOfASchemaThatIsChosenLaterWereNotAdded() throws {
        let store = try makeStore()
        func isListed() throws -> Bool { try #require(try store.schemaGraphState(profileID: profile)).hasListedRoutinesOfScope }
        let archive = SchemaRoutineKey(database: "archive", name: "total", kind: "procedure")
        let whole = SchemaRoutineKey(name: "guard", kind: "trigger")
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop"], now: day(1))
        try pass([total: Source(text: "one")], at: day(1), in: store)
        #expect(try isListed())

        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["archive", "shop"], now: day(2))
        #expect(try !isListed())
        // A list that is cut short does not have them all.
        try pass([total: Source(text: "one")], isWhole: false, at: day(2), in: store)
        #expect(try !isListed())
        try pass([total: Source(text: "one"), close: Source(text: "x"), archive: Source(text: "one"), whole: Source(text: "y")], at: day(3), in: store)
        #expect(try isListed())
        #expect(try counts(store) == [[2, 0, 0]], "one of `shop` and one of no schema are new, and that of `archive` is not")

        // Its routines were deleted when it was taken out.
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop"], now: day(4))
        #expect(try isListed())
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop", "archive"], now: day(4))
        #expect(try !isListed())
        try store.saveSchemaScope(profileID: profile, selectedSchemas: nil, now: day(4))
        #expect(try !isListed())
        try pass([total: Source(text: "one"), close: Source(text: "x"), archive: Source(text: "one"), whole: Source(text: "y")], at: day(5), in: store)
        #expect(try isListed() && counts(store) == [[2, 0, 0]])
    }

    @Test func aPassOfAnotherScopeWritesNothing() throws {
        let store = try makeStore()
        let scope = PassScope(selectedSchemas: #"["other"]"#)
        #expect(throws: ScopeChanged.self) {
            try store.applyRoutineListing(
                profileID: profile, entries: [(key: total, mark: nil, maskedFacts: "{}", isRebuilt: false)], isWhole: true, listGaps: nil,
                place: "db.example", scope: scope, now: day(1)
            )
        }
        #expect(throws: ScopeChanged.self) {
            var changeID: Int64?
            try store.applyRoutineTexts(profileID: profile, [], scope: scope, now: day(1), changeID: &changeID)
        }
        #expect(try count("schema_routine", in: store) == 0)
    }

    @Test func historyEndsAfterNinetyDays() throws {
        let store = try makeStore()
        try pass([total: Source(text: "v1")], at: day(1), in: store)
        for number in 2...4 {
            try pass([total: Source(mark: "\(number)", text: "v\(number)")], at: day(Double(number) * 30), in: store)
        }
        #expect(try counts(store).count == 3)
        #expect(try store.schemaGraphState(profileID: profile)?.routinesFrom == day(1))
        // Those that ended on day 60 and 90 are too old. The version of day 90
        // is there until day 120, so its change stays.
        try store.pruneSchemaHistory(profileID: profile, olderThan: day(100), keepingAtMost: 100)
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.text) == ["v4", "v3"])
        #expect(try marks(store).map(\.at) == [day(120), day(90)])
        #expect(try store.schemaGraphState(profileID: profile)?.routinesFrom == day(90), "what ended until then is not known any more")
        #expect(try count("schema_graph_state", where: "detailsFrom IS NOT NULL", in: store) == 0, "the tables lost nothing")

        try store.pruneSchemaHistory(profileID: profile, olderThan: day(100), keepingAtMost: 0)
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.text) == ["v4"])
        #expect(try text(total, in: store) == "v4")
        #expect(try marks(store).map(\.at) == [day(120)])
        #expect(try store.schemaGraphState(profileID: profile)?.routinesFrom == day(120))
        #expect(try count("store_maintenance", in: store) == 0, "the end of the history does not have the file rewritten")
    }

    // MARK: Deleting

    @Test func deletingAConnectionDeletesItsTexts() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two")], at: day(2), in: store)
        let read = try uses(total, of: "orders", in: store)
        try store.applyRoutineUses(profileID: profile, [read], version: 1)
        try store.deleteProfile(id: profile)
        #expect(try count("schema_routine", in: store) == 0 && count("schema_routine_use", in: store) == 0)

        // An answer that comes after it.
        var changeID: Int64?
        let write = RoutineTextWrite(key: total, maskedFacts: "{}", maskedText: "late", maskVersion: mask)
        #expect(try list([total: Source()], at: day(3), in: store).isEmpty)
        try store.applyRoutineTexts(profileID: profile, [write], scope: nil, now: day(3), changeID: &changeID)
        try store.applyRoutineUses(profileID: profile, [read], version: 1)
        #expect(try count("schema_routine", in: store) == 0 && count("schema_routine_use", in: store) == 0)
        #expect(try store.schemaGraphState(profileID: profile) == nil && changeID == nil)
    }

    @Test func theTextsGoWithTheRowOfTheConnection() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try store.applyRoutineUses(profileID: profile, [uses(total, of: "orders", in: store)], version: 1)
        try store.executeForTesting("DELETE FROM connection_profile")
        #expect(try count("schema_routine", in: store) == 0 && count("schema_routine_use", in: store) == 0)
    }

    @Test func deletingTheStoredSchemaDeletesItsTexts() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two")], at: day(2), in: store)
        try store.applyRoutineUses(profileID: profile, [uses(total, of: "orders", in: store)], version: 1)
        try store.deleteSchemaGraph(profileID: profile)
        #expect(try count("schema_routine", in: store) == 0 && count("schema_routine_use", in: store) == 0)
        #expect(try list([total: Source()], at: day(3), in: store).isEmpty)
        #expect(try count("schema_routine", in: store) == 0, "the schema was deleted while the pass ran")

        // The next reading is a first one.
        try check(store, at: day(4))
        try pass([total: Source(text: "two")], at: day(5), in: store)
        #expect(try marks(store).isEmpty)
    }

    /// The state of a schema that was read again knows of no routines.
    @Test(arguments: [false, true])
    func routinesWithoutTheirStoredSchemaAreRemoved(isReadAgain: Bool) throws {
        let path = temporaryPath()
        defer { removeStore(at: path) }
        let kept = ConnectionProfile(driverID: "postgres", name: "Kept")
        do {
            let store = try makeStore(at: path)
            try pass([total: Source(text: "one")], at: day(1), in: store)
            try store.save(kept, key: key)
            try store.updateSchemaGraphState(profileID: kept.id) { $0.lastCheckedAt = day(1) }
            _ = try store.applyRoutineListing(
                profileID: kept.id, entries: [(key: total, mark: nil, maskedFacts: "{}", isRebuilt: false)], isWhole: true, listGaps: nil,
                place: "db.example", scope: nil, now: day(1)
            )
            try store.executeForTesting("DELETE FROM schema_graph_state WHERE profileID = ?", arguments: [profile])
            if isReadAgain {
                try store.executeForTesting(
                    "INSERT INTO schema_graph_state (profileID, lastCheckedAt) VALUES (?, ?)", arguments: [profile, day(2)]
                )
            }
        }
        let store = try BerryStore(path: path)
        #expect(try store.currentRoutines(profileID: profile).isEmpty)
        #expect(try store.currentRoutines(profileID: kept.id).count == 1)
    }

    /// The same while the store stays open.
    @Test func aStoredSchemaThatIsReadAgainStartsWithoutRoutines() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one"), close: Source(text: "x")], at: day(1), in: store)
        try store.executeForTesting("DELETE FROM schema_graph_state")
        #expect(try pass([total: Source(text: "one")], at: day(2), in: store) == [total])
        #expect(try store.currentRoutines(profileID: profile).map(\.key) == [total] && marks(store).isEmpty)
        #expect(try count("schema_routine", in: store) == 1)
    }

    // MARK: Masks

    @Test func aNewMaskIsNoChange() throws {
        let store = try makeStore()
        try pass([total: Source(facts: "a", text: "PASSWORD 'x'")], mask: 3, at: day(1), in: store)
        let id = try current(total, in: store).id
        try pass([total: Source(mark: "2", facts: "b", text: "PASSWORD '***'")], mask: 4, at: day(2), in: store)
        let now = try current(total, in: store)
        #expect(now.id == id && now.facts == "b" && now.maskVersion == 4)
        #expect(try text(total, in: store) == "PASSWORD '***'")
        #expect(try marks(store).isEmpty && store.routineVersions(profileID: profile, of: total).count == 1)
    }

    @Test func anEarlierMaskIsAppliedAgain() throws {
        let store = try makeStore()
        func masked(_ record: SchemaRoutineRecord) -> (maskedFacts: String, maskedText: String?, gap: String?) {
            (record.facts, record.text?.replacingOccurrences(of: "secret", with: "***"), record.gap)
        }
        try pass([total: Source(text: "secret 1"), close: Source(gap: "encrypted")], mask: 3, at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "secret 2"), close: Source(gap: "encrypted")], mask: 3, at: day(2), in: store)
        // It goes on where the part before ended.
        #expect(try count("store_maintenance", in: store) == 0)
        #expect(try store.maskRoutinesAgain(profileID: profile, version: 4, limit: 2, masked) == 2)
        #expect(try count("store_maintenance", in: store) == 1, "the text before is erased from the file")
        #expect(try store.maskRoutinesAgain(profileID: profile, version: 4, limit: 2, masked) == 1)
        #expect(try store.maskRoutinesAgain(profileID: profile, version: 4, masked) == 0)
        #expect(try store.maskRoutinesAgain(profileID: profile, version: 3, masked) == 0, "an earlier mask does not come back")
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.text) == ["*** 2", "*** 1"])
        #expect(try store.routineVersions(profileID: profile, of: close).map(\.gap) == ["encrypted"])

        // The new mask gives another text for what the server has than for
        // what the earlier one left. That is no change either.
        let server = [total: Source(mark: "2", text: "[masked] 2"), close: Source(gap: "encrypted")]
        #expect(try pass(server, mask: 4, at: day(3), in: store).contains(total))
        #expect(try text(total, in: store) == "[masked] 2")
        #expect(try counts(store) == [[0, 1, 0]])
        #expect(try !pass(server, mask: 4, at: day(4), in: store).contains(total))
    }

    /// The facts of a routine whose text was never answered are masked as well.
    @Test func factsWithoutAnAnswerAreMaskedAgain() throws {
        let store = try makeStore()
        try list([total: Source(facts: "secret")], at: day(1), in: store)
        func mask(_ record: SchemaRoutineRecord) -> (maskedFacts: String, maskedText: String?, gap: String?) { ("***", nil, record.gap) }
        #expect(try store.maskRoutinesAgain(profileID: profile, version: 4, mask) == 1)
        #expect(try store.maskRoutinesAgain(profileID: profile, version: 4, mask) == 0)
        #expect(try current(total, in: store).facts == "***")
        #expect(try pass([total: Source(facts: "[masked]", text: "one")], mask: 4, at: day(2), in: store) == [total])
        #expect(try current(total, in: store).facts == "[masked]" && marks(store).isEmpty)

        let plan = try store.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + BerryStore.outdatedMasksSQL, arguments: [profile, 4, 200])
                .map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("schema_routine_mask (profileID=? AND maskVersion=?)") }, "\(plan)")
        #expect(plan.contains { $0.contains("schema_routine_mask (profileID=? AND maskVersion<?)") }, "\(plan)")
        #expect(!plan.contains { $0.hasPrefix("SCAN") || $0.contains("TEMP B-TREE") }, "\(plan)")
    }

    /// The person turns the texts off while an earlier mask is replaced.
    @Test func aDeletedTextIsNotMaskedBackIn() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], mask: 3, at: day(1), in: store)
        try store.maskRoutinesAgain(profileID: profile, version: 4) { record in
            try turnTexts(off: true, in: store)
            return (record.facts, record.text, nil)
        }
        #expect(try text(total, in: store) == nil)
        #expect(try current(total, in: store).gap == BerryStore.textNotKept)
    }

    // MARK: Turning the texts off

    private func turnTexts(off: Bool, in store: BerryStore) throws {
        try store.updateConnection(id: profile, key: key) { $0.keepsRoutineTexts = !off }
    }

    private func textCount(in store: BerryStore) throws -> Int { try count("schema_routine", where: "text IS NOT NULL", in: store) }

    /// `confirm` writes the row only when the address is not sealed, and as it
    /// reads by then, so something else turned the texts off before it.
    @Test(arguments: ["save", "save with a key", "confirm", "updateConnection", "restore", "keepStrictProtection"])
    func everyWayToSaveAProfileDeletesTheTexts(way: String) throws {
        let store = try makeStore()
        try turnTexts(off: true, in: store)
        let off = try #require(try store.sealedConnection(id: profile, key: key))
        try turnTexts(off: false, in: store)
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try pass([total: Source(mark: "2", text: "two")], at: day(2), in: store)
        #expect(try textCount(in: store) == 2)

        switch way {
        case "save": try store.save(off.stored)
        case "save with a key": try store.save(off.stored, key: key)
        case "confirm":
            try store.executeForTesting("UPDATE connection_profile SET host = 'other.example', keepsRoutineTexts = 0")
            let shown = try #require(try store.sealedConnection(id: profile, key: key))
            #expect(try store.confirm([shown], key: key) == [profile])
        case "updateConnection": try turnTexts(off: true, in: store)
        case "restore": try store.restore(off)
        default:
            try store.executeForTesting("UPDATE connection_profile SET isReadOnly = 1")
            let shown = try #require(try store.sealedConnection(id: profile, key: key))
            #expect(try store.keepStrictProtection(of: shown, key: key))
        }
        #expect(try textCount(in: store) == 0, "also those of closed versions")
        #expect(try store.sealedConnection(id: profile, key: key)?.stored.keepsRoutineTexts == false)
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.gap) == [BerryStore.textNotKept, BerryStore.textNotKept])
    }

    /// SQLite leaves what is deleted in free pages and in the WAL. The rows
    /// can also go without a function of the store that knows them.
    @Test(arguments: [
        "texts turned off", "connection deleted", "schema deleted", "scope narrowed", "row of the connection deleted", "state deleted",
    ])
    func theFileKeepsNoCopyOfADeletedText(way: String) throws {
        let path = temporaryPath()
        defer { removeStore(at: path) }
        var pieces: [Data] = []
        func isInFile() -> Bool {
            let files = ["", "-wal"].compactMap { FileManager.default.contents(atPath: path + $0) }
            return pieces.contains { piece in files.contains { $0.range(of: piece) != nil } }
        }
        do {
            let store = try makeStore(at: path)
            // So that there is something left for the rewrite.
            try store.executeForTesting("PRAGMA secure_delete = OFF")
            // Random, so that it fills several pages also when compressed.
            func long() -> String { (0..<400).map { _ in UUID().uuidString }.joined() }
            // A closed version and the current one, each with a text.
            try pass([total: Source(text: long())], at: day(1), in: store)
            try pass([total: Source(mark: "2", text: long())], at: day(2), in: store)
            // A text is stored compressed, so its own characters are not there.
            let stored = try store.read { try Data.fetchAll($0, sql: "SELECT text FROM schema_routine WHERE text IS NOT NULL") }
            try #require(stored.count == 2)
            pieces = stored.flatMap { text in
                stride(from: 0, to: text.count - 64, by: 512).map { text.subdata(in: $0..<($0 + 64)) }
            }
            #expect(isInFile())

            switch way {
            case "texts turned off": try turnTexts(off: true, in: store)
            case "connection deleted": try store.deleteProfile(id: profile)
            case "schema deleted": try store.deleteSchemaGraph(profileID: profile)
            case "scope narrowed": try store.saveSchemaScope(profileID: profile, selectedSchemas: ["other"], now: day(3))
            case "row of the connection deleted": try store.executeForTesting("DELETE FROM connection_profile")
            default: try store.executeForTesting("DELETE FROM schema_graph_state")
            }
            // Without the state the rows are found when the store is opened.
            let isFoundLater = way == "state deleted"
            #expect(try textCount(in: store) == (isFoundLater ? 2 : 0))
            #expect(try count("store_maintenance", in: store) == (isFoundLater ? 0 : 1))
            #expect(isInFile())
        }
        let store = try BerryStore(path: path)
        #expect(try textCount(in: store) == 0 && count("store_maintenance", in: store) == 1)
        store.eraseDeletedContent()
        #expect(!isInFile())
        #expect(try count("store_maintenance", in: store) == 0)
    }

    /// The connection counts as the strictest one then, and nothing is written
    /// before the person decides.
    @Test func aBrokenSealAloneDeletesNothing() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try store.executeForTesting("UPDATE connection_profile SET isReadOnly = 1")
        let changed = try #require(try store.sealedConnections(key: key).first)
        #expect(!changed.isProtectionSealed && !changed.profile.keepsRoutineTexts && changed.stored.keepsRoutineTexts)
        #expect(try text(total, in: store) == "one")
        #expect(try store.confirm([changed], key: key) == [profile])
        #expect(try text(total, in: store) == "one")
    }

    @Test func turningTextsOffKeepsOtherReasons() throws {
        let store = try makeStore()
        let server = [total: Source(facts: "a", text: "one"), close: Source(gap: "encrypted")]
        try pass(server, at: day(1), in: store)
        try store.applyRoutineUses(profileID: profile, [uses(total, of: "orders", in: store)], version: 1)
        try turnTexts(off: true, in: store)
        #expect(try current(total, in: store).gap == BerryStore.textNotKept)
        #expect(try current(close, in: store).gap == "encrypted")
        #expect(try current(total, in: store).facts == "a")
        #expect(try store.routineUses(profileID: profile, of: ("shop", "orders")).map(\.routine) == [total])
    }

    /// The text of an earlier reading was still there. That the last one gave
    /// none is as true without it, and the next one asks for it again.
    @Test func turningTextsOffKeepsWhyTheLastReadingGaveNone() throws {
        let store = try makeStore()
        try pass([total: Source(text: "one")], at: day(1), in: store)
        try pass([total: Source(gap: "locked", isRebuilt: true)], at: day(2), in: store)
        #expect(try text(total, in: store) == "one" && current(total, in: store).gap == "locked")
        try turnTexts(off: true, in: store)
        #expect(try text(total, in: store) == nil && current(total, in: store).gap == "locked")
        #expect(try pass([total: Source(text: "")], at: day(3), in: store) == [total])
    }

    /// The texts are still read, for the uses, and go no further.
    @Test func savingAgainWithTextsOffChangesNothing() throws {
        let store = try makeStore()
        try turnTexts(off: true, in: store)
        #expect(try count("store_maintenance", in: store) == 0, "there was no text to erase")
        let server = [total: Source(text: "one"), close: Source(gap: "encrypted")]
        try pass(server, at: day(1), in: store)
        #expect(try textCount(in: store) == 0)
        let kept = try current(total, in: store)
        #expect(kept.gap == BerryStore.textNotKept && kept.textReadAt == day(1))
        #expect(try !pass(server, at: day(2), in: store).contains(total), "it is not read each time")

        let rows = try store.currentRoutines(profileID: profile)
        try turnTexts(off: true, in: store)
        try store.save(try #require(try store.allProfiles().first), key: key)
        #expect(try store.currentRoutines(profileID: profile) == rows)

        // Another text shows by its mark alone, and its uses are not known.
        try store.applyRoutineUses(profileID: profile, [uses(total, of: "orders", in: store)], version: 1)
        try pass([total: Source(mark: "2", text: "two"), close: Source(gap: "encrypted")], at: day(3), in: store)
        #expect(try textCount(in: store) == 0 && marks(store).isEmpty)
        #expect(try current(total, in: store).usesVersion == 0)
        // Its facts are kept, so they still make a version.
        try pass([total: Source(mark: "2", facts: "b", text: "two"), close: Source(gap: "encrypted")], at: day(4), in: store)
        #expect(try textCount(in: store) == 0 && counts(store) == [[0, 1, 0]])

        try turnTexts(off: false, in: store)
        #expect(try pass([total: Source(mark: "2", facts: "b", text: "two")], at: day(5), in: store) == [total])
        #expect(try text(total, in: store) == "two")
        #expect(try current(total, in: store).gap == nil)
        #expect(try counts(store) == [[0, 0, 1], [0, 1, 0]], "a text that is kept again is no change")
    }

    // MARK: Uses

    /// Taken from the text that is current now.
    private func uses(
        _ key: SchemaRoutineKey, of tables: String..., action: String = "reads", in store: BerryStore
    ) throws -> RoutineUsesWrite {
        let id = try #require(try current(key, in: store).id)
        return RoutineUsesWrite(id: id, uses: #"{"tables":\#(tables.count)}"#, rows: tables.map {
            SchemaRoutineUseRecord(
                routine: key, targetDatabase: "shop", targetName: $0, targetKind: "table", action: action, basis: "text"
            )
        })
    }

    @Test func usesAreFoundByTheirTarget() throws {
        let store = try makeStore()
        let server = [total: Source(text: "one"), close: Source(text: "x")]
        try pass(server, at: day(1), in: store)
        let first = try [uses(total, of: "orders", "lines", in: store), uses(close, of: "orders", "orders", in: store)]
        try store.applyRoutineUses(profileID: profile, first, version: 1)
        #expect(try store.routineUses(profileID: profile, of: ("shop", "orders")).map(\.routine) == [close, total])
        #expect(try store.routineUses(profileID: profile, of: ("shop", "lines")).map(\.routine) == [total])
        #expect(try store.routineUses(profileID: profile, of: (nil, "orders")).isEmpty)
        #expect(try store.routineUses(profileID: profile).count == 3)
        #expect(try current(total, in: store).uses == #"{"tables":2}"# && current(total, in: store).usesVersion == 1)

        // Read again, and by a reader that finds more.
        try store.applyRoutineUses(profileID: profile, [uses(total, of: "lines", action: "writes", in: store)], version: 2)
        #expect(try store.routineUses(profileID: profile, of: ("shop", "orders")).map(\.routine) == [close])
        #expect(try store.routineUses(profileID: profile, of: ("shop", "lines")).map(\.action) == ["writes"])

        // Those of another text are not those of this one.
        try pass([total: Source(mark: "2", text: "two"), close: Source(mark: "2", text: "x")], at: day(2), in: store)
        #expect(try current(total, in: store).usesVersion == 0 && current(total, in: store).uses == nil)
        #expect(try current(close, in: store).usesVersion == 1)
        #expect(try store.routineUses(profileID: profile).map(\.routine) == [close])
        // An answer that comes late is about the version before.
        try store.applyRoutineUses(profileID: profile, first, version: 3)
        #expect(try current(total, in: store).usesVersion == 0 && current(close, in: store).usesVersion == 3)
        #expect(try store.routineUses(profileID: profile).map(\.routine) == [close])

        let plan = try store.read { db in
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + BerryStore.routineUsesSQL(ofOne: true), arguments: [profile, "shop", "orders"]
            ).map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("schema_routine_use_target (profileID=? AND targetDatabase=? AND targetName=?)") }, "\(plan)")
        #expect(!plan.contains { $0.hasPrefix("SCAN") }, "\(plan)")
    }

    // MARK: Size and print

    @Test func twentyThousandRoutinesAreReadInTime() throws {
        let path = temporaryPath()
        defer { removeStore(at: path) }
        let store = try makeStore(at: path)
        let facts = #"{"settings":"\#(String(repeating: "x", count: 400))"}"#
        let entries = (0..<20_000).map {
            (key: SchemaRoutineKey(database: "shop", name: "routine_\($0)", kind: "function"), mark: Optional("1"), maskedFacts: facts,
             isRebuilt: false)
        }
        // Random, so that a text keeps its size when it is compressed.
        let body = (0..<100).map { _ in UUID().uuidString }.joined()
        func list(at date: Date) throws -> Int {
            try store.applyRoutineListing(
                profileID: profile, entries: entries, isWhole: true, listGaps: nil, place: "db.example", scope: nil, now: date
            ).count
        }
        let clock = ContinuousClock()
        var asked = 0, masked = 0
        let first = try clock.measure { asked = try list(at: day(1)) }
        #expect(asked == 20_000)
        let texts = try clock.measure {
            var changeID: Int64?
            for start in stride(from: 0, to: entries.count, by: 500) {
                let part = entries[start..<(start + 500)].enumerated().map { index, entry in
                    RoutineTextWrite(
                        key: entry.key, mark: "1", maskedFacts: facts, maskedText: "\(start + index) \(body)", maskVersion: mask
                    )
                }
                try store.applyRoutineTexts(profileID: profile, part, scope: nil, now: day(1), changeID: &changeID)
            }
        }
        let second = try clock.measure { asked = try list(at: day(2)) }
        #expect(asked == 0)
        let again = try clock.measure {
            while case let count = try store.maskRoutinesAgain(profileID: profile, version: 4, { ($0.facts, $0.text, $0.gap) }), count > 0 {
                masked += count
            }
        }
        #expect(masked == 20_000)
        // Far above what it takes, to find a cost that grows with the square.
        #expect(first < .seconds(20) && second < .seconds(20), "\(first), \(second)")
        #expect(texts < .seconds(60) && again < .seconds(60), "\(texts), \(again)")
    }

    @Test func aPrintedValueHoldsNoText() {
        let write = RoutineTextWrite(key: total, maskedFacts: "secret", maskedText: "secret", maskVersion: mask)
        let record = SchemaRoutineRecord(key: total, facts: "secret", text: "secret", uses: "secret", usesVersion: 1, firstSeen: day(1))
        let read = RoutineUsesWrite(id: 1, uses: "secret", rows: [])
        for value in [write, record, read] as [Any] {
            var dumped = ""
            dump(value, to: &dumped)
            #expect(!"\(value) \(String(reflecting: value)) \(dumped)".contains("secret"))
        }
    }

    // MARK: Other versions of the app

    /// Version 1.4.0 can go on with the store: it writes the rows it knows
    /// without the new columns.
    @Test func versionOneFourCanGoOnWithTheStore() throws {
        let path = temporaryPath()
        defer { removeStore(at: path) }
        func insert(_ id: UUID, _ name: String, _ db: Database) throws {
            try db.execute(sql: """
                INSERT INTO connection_profile
                    (id, driverID, name, sortOrder, createdAt, tlsMode, sshEnabled, historyEnabled, elasticsearchAPIKeyEnabled)
                VALUES (?, 'postgres', ?, 0, ?, 'prefer', 0, 1, 0)
                """, arguments: [id, name, day(0)])
            try db.execute(sql: "INSERT INTO schema_graph_state (profileID, lastCheckedAt) VALUES (?, ?)", arguments: [id, day(1)])
            try db.execute(sql: "INSERT INTO schema_change (profileID, at, added) VALUES (?, ?, 1)", arguments: [id, day(1)])
        }
        do {
            let queue = try DatabaseQueue(path: path, configuration: BerryStoreMigrationRecoveryTests.configuration)
            try BerryStore.migrator.migrate(queue, upTo: "v252-measurement")
            try queue.write { try insert(profile, "Shop", $0) }
        }
        let store = try BerryStore(path: path)
        let later = UUID()
        try store.write { try insert(later, "Later", $0) }
        for id in [profile, later] {
            #expect(try store.sealedConnection(id: id, key: nil)?.stored.keepsRoutineTexts == true)
            let mark = try #require(try store.schemaChangeMarks(profileID: id).first)
            #expect(mark.itemCount == 1 && mark.routineCount == 0)
            #expect(try store.schemaGraphState(profileID: id)?.routinesFrom == nil)
        }
        try pass([total: Source(text: "one")], at: day(2), in: store)
        #expect(try text(total, in: store) == "one")
        // What it writes of a connection leaves the texts alone.
        try store.executeForTesting("UPDATE connection_profile SET name = 'Other', historyEnabled = 0 WHERE id = ?", arguments: [profile])
        #expect(try text(total, in: store) == "one")

        // This is how it ends the history of changes.
        try pass([total: Source(mark: "2", text: "two")], at: day(3), in: store)
        try store.executeForTesting("""
            DELETE FROM schema_change
            WHERE profileID = ? AND at < ? AND id NOT IN (
                SELECT changeID FROM schema_object WHERE profileID = ? AND changeID IS NOT NULL
                UNION SELECT removedByChangeID FROM schema_object WHERE profileID = ? AND removedByChangeID IS NOT NULL
                UNION SELECT changeID FROM schema_relation WHERE profileID = ? AND changeID IS NOT NULL
                UNION SELECT removedByChangeID FROM schema_relation WHERE profileID = ? AND removedByChangeID IS NOT NULL
                UNION SELECT changeID FROM schema_rules_change WHERE profileID = ?
            )
            """, arguments: [profile, day(100), profile, profile, profile, profile, profile])
        #expect(try marks(store).isEmpty)
        #expect(try store.routineVersions(profileID: profile, of: total).map(\.text) == ["two", "one"])
        try pass([total: Source(mark: "3", text: "three")], at: day(4), in: store)
        #expect(try counts(store) == [[0, 1, 0]])

        // It orders and ends the rewrite of the file by the name of the task.
        try store.executeForTesting("DELETE FROM connection_profile WHERE id = ?", arguments: [profile])
        try store.executeForTesting("INSERT OR IGNORE INTO store_maintenance (task) VALUES ('erase-masked-passwords')")
        #expect(try count("store_maintenance", where: "task = 'erase-masked-passwords' AND tries = 0", in: store) == 1)
        try store.executeForTesting("DELETE FROM store_maintenance WHERE task = 'erase-masked-passwords'")
        #expect(try count("store_maintenance", in: store) == 0)
    }
}
