import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Schema baseline")
struct SchemaBaselineTests {
    private typealias Object = SchemaSnapshot.Object
    private let profile = UUID()

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func make(_ driver: String = "postgres") throws -> (store: BerryStore, baselines: SchemaBaselines) {
        let store = try BerryStore(path: ":memory:")
        try store.save(ConnectionProfile(id: profile, driverID: driver, name: "Shop"))
        return (store, SchemaBaselines(store: store))
    }

    /// The recorded schema as a check at `date` takes it.
    private func schema(
        _ objects: [Object], at date: Date, _ engine: SchemaSnapshot.Engine = .postgres, seesEverything: Bool = true
    ) -> SchemaSnapshot {
        let schemas = Set(objects.compactMap(\.key.database)).sorted()
        var snapshot = SchemaSnapshot(
            engine: engine, version: "1", readAt: date, schemas: schemas, objects: objects,
            facts: CatalogFacts(database: "shop", collation: "C", seesEverything: seesEverything)
        )
        snapshot.origin = .history
        return snapshot
    }

    private func orders(_ indexes: String..., comment: String? = nil) -> Object {
        var rules = TableRules()
        rules.indexes = indexes.map { TableRules.Index(name: $0, method: "btree", isUnique: false, parts: [.init("id")]) }
        if let comment {
            var column = TableRules.Column(name: "id")
            column.comment = comment
            rules.columns = [column]
        }
        return Compared.table("orders", [Compared.column("id")], rules: rules)
    }

    private var notes: Object { Compared.table("notes", [Compared.column("id")]) }

    private func check(_ baselines: SchemaBaselines, _ snapshot: SchemaSnapshot) throws -> SchemaBaseline.Check {
        let start = try #require(try baselines.baseline(of: profile))
        return try #require(try baselines.check(snapshot, since: start, at: snapshot.readAt).check)
    }

    /// A decision about `current`, which was compared last.
    private func decide(
        _ baselines: SchemaBaselines, _ decision: SchemaBaselines.Decision, on current: SchemaSnapshot, at date: Date
    ) throws -> SchemaBaseline {
        let start = try #require(try baselines.baseline(of: profile))
        return try baselines.check(current, since: start, deciding: decision, at: date)
    }

    /// What a person accepts of the differences that are shown.
    private func shown(_ baselines: SchemaBaselines, _ current: SchemaSnapshot) throws -> [SchemaBaseline.Accepted] {
        let baseline = try #require(try baselines.baseline(of: profile))
        let settings = SchemaComparison.Settings(ignored: baseline.ignored)
        let comparison = try SchemaComparison(source: baselines.schema(of: baseline), target: current, settings: settings)
        return comparison.entries.filter(\.isDifference).map { SchemaBaselines.accepted($0, in: comparison) }
    }

    @Test("Cases 1, 5 and 6: nothing counts until something changes, and a reverted change leaves both moments")
    func aChangeCountsUntilItIsReverted() throws {
        let (_, baselines) = try make()
        let first = schema([orders(), notes], at: day(1))
        let pinned = try baselines.pin(first, from: .now, for: profile, at: day(1))
        #expect(pinned.check == nil && pinned.takenAt == day(1) && pinned.source == .now)
        let clean = try check(baselines, first)
        #expect(clean.counted == 0 && clean.problem == nil && clean.isSure && clean.finishedAt == day(1))
        #expect(try baselines.drifts(of: profile).isEmpty)

        #expect(try check(baselines, schema([orders("by_id"), notes], at: day(2))).counted == 1)
        #expect(try check(baselines, schema([orders("by_id")], at: day(3))).counted == 2)
        #expect(try baselines.drifts(of: profile).map(\.endedAt) == [nil])
        let before = try #require(try baselines.baseline(of: profile))
        #expect(try check(baselines, schema([orders(), notes], at: day(4))).counted == 0)
        let drift = try #require(try baselines.drifts(of: profile).first)
        #expect(drift.beganAt == day(2) && drift.endedAt == day(4) && drift.reason == .matched)
        // A reading that began before that one is not written, whatever its
        // clock says.
        #expect(throws: SchemaBaselines.Refusal.outdated) {
            try baselines.check(schema([notes], at: day(9)), since: before, at: day(9))
        }
        #expect(try baselines.baseline(of: profile)?.check?.at == day(4))
    }

    @Test("Cases 7, 8, 9 and 17: an accepted difference stays out until the object changes once more")
    func anAcceptedDifferenceIsNotCounted() throws {
        let path = NSTemporaryDirectory() + "berry-baseline-\(UUID().uuidString).sqlite"
        var store = try BerryStore(path: path)
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        var baselines = SchemaBaselines(store: store)
        try baselines.pin(schema([orders(), notes], at: day(1)), from: .now, for: profile, at: day(1))
        let changed = schema([orders("by_id"), notes], at: day(2))
        #expect(try check(baselines, changed).counted == 1)
        let accepted = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2.5))
        #expect(accepted.check?.counted == 0 && accepted.check?.accepted == 1)
        #expect(try baselines.drifts(of: profile).map(\.reason) == [.accepted])

        // After a restart, also at a later check.
        store = try BerryStore(path: path)
        baselines = SchemaBaselines(store: store)
        let later = try check(baselines, schema([orders("by_id"), notes], at: day(3)))
        #expect(later.counted == 0 && later.accepted == 1 && later.problem == nil)
        #expect(try check(baselines, schema([orders("by_id", "again"), notes], at: day(4))).counted == 1)
        // What was accepted is forgotten once the object was another one.
        #expect(try check(baselines, schema([orders("by_id"), notes], at: day(5))).counted == 1)
        #expect(try check(baselines, schema([orders(), notes], at: day(6))).counted == 0)
        #expect(try check(baselines, schema([orders("by_id"), notes], at: day(7))).counted == 1)
        // A table that is gone, and taking the answer back.
        let gone = schema([notes], at: day(8))
        let marks = try shown(baselines, gone)
        #expect(marks.map(\.mark) == ["absent"])
        #expect(try decide(baselines, .accept(marks), on: gone, at: day(8)).check?.counted == 0)
        let back = try decide(baselines, .countAgain(marks.map(\.key)), on: gone, at: day(8))
        #expect(back.check?.counted == 1 && back.accepted == [])
    }

    @Test("Case 5: a default with a masked password drifts by what is visible of it") func aMaskedDefault() throws {
        func mail(_ host: String, _ password: String = SQLSecretRedactor.mask) -> Object {
            Compared.table("mail", [Compared.column("url", "text", default: "'host=\(host) password=\(password)'::text")])
        }
        let (_, baselines) = try make()
        try baselines.pin(schema([mail("db")], at: day(1)), from: .now, for: profile, at: day(1))
        // The baseline beside itself.
        let same = try check(baselines, schema([mail("db")], at: day(2)))
        #expect(same.counted == 0 && same.problem == nil && same.isSure)
        #expect(try baselines.drifts(of: profile).isEmpty)
        let moved = schema([mail("db2")], at: day(3))
        #expect(try check(baselines, moved).counted == 1)
        #expect(try decide(baselines, .accept(try shown(baselines, moved)), on: moved, at: day(3)).check?.accepted == 1)
        #expect(try check(baselines, schema([mail("db3")], at: day(4))).counted == 1)
        let back = try check(baselines, schema([mail("db")], at: day(5)))
        #expect(back.counted == 0 && back.isSure)
    }

    @Test("Case 5: a default that is kept back as a whole is no drift") func aDefaultThatIsKeptBack() throws {
        func mail(_ value: String?) -> Object { Compared.table("mail", [Compared.column("smtp_password", "text", default: value)]) }
        let (_, baselines) = try make()
        try baselines.pin(schema([mail(TableRules.keptBack)], at: day(1)), from: .now, for: profile, at: day(1))
        let same = try check(baselines, schema([mail(TableRules.keptBack)], at: day(2)))
        #expect(same.counted == 0 && same.problem == nil && same.isSure)
        // Whether the known one is the same nobody can tell.
        let known = try check(baselines, schema([mail("'x7Kq'::text")], at: day(3)))
        #expect(known.counted == 0 && known.problem == nil && !known.isSure)
        // That there is none any more can be told.
        let dropped = try check(baselines, schema([mail(nil)], at: day(4)))
        #expect(dropped.counted == 1 && dropped.isSure)
        #expect(try baselines.drifts(of: profile).map(\.endedAt) == [nil])
    }

    @Test("Case 8: a difference that changed after it was shown is not accepted")
    func whatWasNotShownIsNotAccepted() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([orders()], at: day(1)), from: .now, for: profile, at: day(1))
        let marks = try shown(baselines, schema([orders("by_id")], at: day(2)))
        let now = schema([orders("by_id", "newer")], at: day(3))
        #expect(try decide(baselines, .accept(marks), on: now, at: day(3)).check?.counted == 1)
    }

    @Test("Case 10: with the present schema as the baseline nothing counts, and the drift ends for that")
    func thePresentSchemaBecomesTheBaseline() throws {
        let (_, baselines) = try make()
        let old = try baselines.pin(schema([orders()], at: day(1)), from: .now, for: profile, at: day(1))
        let changed = schema([orders("by_id")], at: day(2))
        #expect(try check(baselines, changed).counted == 1)
        try baselines.pin(changed, from: .now, for: profile, at: day(3))
        #expect(try check(baselines, changed).counted == 0)
        let drifts = try baselines.drifts(of: profile)
        #expect(drifts.map(\.reason) == [.renewed] && drifts.map(\.endedAt) == [day(3)])
        #expect(throws: SchemaBaselines.Refusal.replaced) {
            try baselines.check(changed, since: old, deciding: .ignore([.comments]), at: day(4))
        }
    }

    @Test("Case 11: a reading that failed says so, and what was found before stays")
    func aFailedReadingIsNoAllClear() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([orders()], at: day(1)), from: .now, for: profile, at: day(1))
        let changed = schema([orders("by_id")], at: day(2))
        _ = try check(baselines, changed)
        try baselines.noteFailure(.connectionFailed, of: profile, at: day(3))
        let failed = try #require(try baselines.baseline(of: profile)?.check)
        #expect(failed.problem == .failed(code: "connection_failed") && failed.counted == 1)
        #expect(failed.at == day(3) && failed.finishedAt == day(2))
        // An answer in between takes nothing of that back.
        let marks = try shown(baselines, changed)
        let answered = try decide(baselines, .accept(marks), on: changed, at: day(4))
        #expect(answered.check?.counted == 0 && answered.check?.problem == .failed(code: "connection_failed"))
        #expect(answered.check?.at == day(3) && answered.check?.finishedAt == day(2))
        #expect(try baselines.drifts(of: profile).map(\.endedAt) == [nil])
        let good = try check(baselines, schema([orders()], at: day(5)))
        #expect(good.problem == nil && good.counted == 0)
        #expect(try baselines.drifts(of: profile).map(\.endedAt) == [day(5)])

        // A table that was listed and not described.
        let key = notes.key
        try baselines.pin(schema([orders(), notes], at: day(5)), from: .now, for: profile, at: day(5))
        let half = schema([orders(), Object(key: key, definition: nil, rules: nil, unread: .noAnswer)], at: day(6))
        #expect(try check(baselines, half).problem == .notRead(1))
    }

    @Test("Case 12: a right that was lost is no all-clear, and one that was never there is told otherwise")
    func aLostRightIsNoAllClear() throws {
        let (_, baselines) = try make("sqlserver")
        let first = schema([orders()], at: day(1), .sqlserver, seesEverything: false)
        try baselines.pin(first, from: .now, for: profile, at: day(1))
        let never = try check(baselines, first)
        #expect(never.problem == nil && never.counted == 0 && !never.isSure)
        #expect(try check(baselines, schema([orders()], at: day(2), .sqlserver)).isSure == false)
        #expect(try check(baselines, schema([orders()], at: day(3), .sqlserver, seesEverything: false)).problem == .rights)
        #expect(try check(baselines, schema([orders()], at: day(4), .sqlserver)).problem == nil)
    }

    @Test("Case 12: a table the account no longer sees is not checked, and what was accepted of it is kept")
    func aHiddenTableIsNoDrift() throws {
        let (_, baselines) = try make("sqlserver")
        let log = Compared.table("log", [Compared.column("id")])
        try baselines.pin(schema([orders(), notes, log], at: day(1), .sqlserver), from: .now, for: profile, at: day(1))
        let changed = schema([orders("by_id"), notes, log], at: day(2), .sqlserver)
        #expect(try check(baselines, changed).counted == 1)
        _ = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2))
        let before = try baselines.drifts(of: profile)

        // `orders`, which was accepted, and `notes` are hidden.
        let hidden = schema([log], at: day(3), .sqlserver, seesEverything: false)
        let lost = try check(baselines, hidden)
        #expect(lost.counted == 0 && lost.problem == .rights && lost.accepted == 0 && lost.finishedAt == day(2))
        #expect(lost.unchecked?.count == 2 && lost.unchecked?.since == day(3))
        #expect(try baselines.drifts(of: profile) == before)
        let answers = try baselines.baseline(of: profile)?.accepted
        #expect(answers?.map(\.key.name) == ["orders"] && answers?.map(\.isUnseen) == [true])
        // What the account does see still counts.
        let wider = Compared.table("log", [Compared.column("id"), Compared.column("note", "text")])
        #expect(try check(baselines, schema([wider], at: day(4), .sqlserver, seesEverything: false)).counted == 1)

        let back = try check(baselines, schema([orders("by_id"), notes, log], at: day(5), .sqlserver))
        #expect(back.counted == 0 && back.accepted == 1 && back.problem == nil && back.unchecked == nil)
        #expect(try check(baselines, schema([orders("by_id", "again"), notes, log], at: day(6), .sqlserver)).counted == 1)
    }

    @Test("Case 12: a part of an accepted table that went with a right is not checked, and ignoring more forgets no answer")
    func aHiddenPartOfAnAcceptedTable() throws {
        let (_, baselines) = try make("sqlserver")
        try baselines.pin(schema([orders("by_id"), notes], at: day(1), .sqlserver), from: .now, for: profile, at: day(1))
        _ = try check(baselines, schema([orders("by_id"), notes], at: day(1), .sqlserver))
        let changed = schema([orders("by_id", "added"), notes], at: day(2), .sqlserver)
        _ = try check(baselines, changed)
        _ = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2))
        // Once without any index, and once as in the baseline.
        for (number, table) in [(3.0, orders()), (4, orders("by_id"))] {
            let found = try check(baselines, schema([table, notes], at: day(number), .sqlserver, seesEverything: false))
            #expect(found.counted == 0 && found.problem == .rights && found.accepted == 0 && found.unchecked?.count == 1)
        }
        let hidden = schema([notes], at: day(5), .sqlserver, seesEverything: false)
        _ = try check(baselines, hidden)
        #expect(try decide(baselines, .ignore([.names]), on: hidden, at: day(5)).accepted.map(\.key.name) == ["orders"])
    }

    @Test("Case 12: for an account that never saw everything, a missing table is not checked until a person says it is gone")
    func aMissingTableWithoutRights() throws {
        let (_, baselines) = try make("sqlserver")
        let first = schema([orders("by_id"), notes], at: day(1), .sqlserver, seesEverything: false)
        try baselines.pin(first, from: .now, for: profile, at: day(1))
        #expect(try check(baselines, first).problem == nil)
        let missing = schema([orders("by_id")], at: day(2), .sqlserver, seesEverything: false)
        let found = try check(baselines, missing)
        #expect(found.counted == 0 && found.problem == .hidden(1))
        #expect(try baselines.drifts(of: profile).isEmpty)
        let answered = try decide(baselines, .accept(try shown(baselines, missing)), on: missing, at: day(2))
        #expect(answered.check?.problem == nil && answered.check?.accepted == 1)
        // It sees this table, so what is missing in it is a change.
        #expect(try check(baselines, schema([orders()], at: day(3), .sqlserver, seesEverything: false)).counted == 1)
    }

    // MARK: What an account does not see

    /// With the type of its column, and with what the account may not see of
    /// its rules left out.
    private func shop(_ type: String = "int", _ rules: TableRules = TableRules()) -> Object {
        Compared.table("orders", [Compared.column("id", type)], rules: rules)
    }

    private func indexed(_ names: String...) -> TableRules {
        var rules = TableRules()
        rules.indexes = names.map { TableRules.Index(name: $0, method: "btree", isUnique: false, parts: [.init("id")]) }
        return rules
    }

    @Test("Case 8: after a lost right, an accepted table that the account sees counts again when it changes")
    func aVisibleChangeAfterALostRight() throws {
        let (_, baselines) = try make("sqlserver")
        let first = schema([shop(), notes], at: day(1), .sqlserver)
        try baselines.pin(first, from: .now, for: profile, at: day(1))
        _ = try check(baselines, first)
        // Accepted once the right is gone.
        let added = schema([shop("int", indexed("by_id")), notes], at: day(2), .sqlserver, seesEverything: false)
        #expect(try check(baselines, added).counted == 1)
        let answered = try decide(baselines, .accept(try shown(baselines, added)), on: added, at: day(2))
        #expect(answered.check?.counted == 0 && answered.check?.accepted == 1)
        let widened = schema([shop("bigint", indexed("by_id")), notes], at: day(3), .sqlserver, seesEverything: false)
        let found = try check(baselines, widened)
        #expect(found.counted == 1 && found.accepted == 0 && found.problem == .rights && found.unchecked == nil)
        #expect(try baselines.baseline(of: profile)?.accepted == [])
        // The account saw the index when it was accepted, so it is gone.
        _ = try decide(baselines, .accept(try shown(baselines, widened)), on: widened, at: day(3))
        let dropped = schema([shop("bigint"), notes], at: day(4), .sqlserver, seesEverything: false)
        #expect(try check(baselines, dropped).counted == 1)
    }

    @Test("Case 8: a visible change counts also in a table that was accepted before the right was lost")
    func aVisibleChangeBesideAHiddenPart() throws {
        let (_, baselines) = try make("sqlserver")
        try baselines.pin(schema([shop(), notes], at: day(1), .sqlserver), from: .now, for: profile, at: day(1))
        let added = schema([shop("int", indexed("by_id", "hidden")), notes], at: day(2), .sqlserver)
        _ = try check(baselines, added)
        _ = try decide(baselines, .accept(try shown(baselines, added)), on: added, at: day(2))
        let partly = schema([shop("int", indexed("by_id")), notes], at: day(3), .sqlserver, seesEverything: false)
        let hidden = try check(baselines, partly)
        #expect(hidden.counted == 0 && hidden.accepted == 0 && hidden.unchecked?.count == 1)
        let widened = schema([shop("bigint", indexed("by_id")), notes], at: day(4), .sqlserver, seesEverything: false)
        let found = try check(baselines, widened)
        #expect(found.counted == 1 && found.unchecked == nil)
        #expect(try baselines.baseline(of: profile)?.accepted == [])
    }

    @Test("Case 12: hidden parts of a table that was not accepted are not checked, and a visible change beside them counts")
    func hiddenPartsOfAnyTable() throws {
        let (_, baselines) = try make("mysql")
        var whole = indexed("by_id")
        whole.constraints = [.init(name: "positive", kind: .check, definition: "id > 0")]
        whole.foreignKeys = [Compared.key(to: "customers", onDelete: .cascade)]
        let first = schema([shop("int", whole), notes], at: day(1), .mariadb)
        try baselines.pin(first, from: .now, for: profile, at: day(1))
        #expect(try check(baselines, first).problem == nil)
        // An index is missing, and what a key does on delete is not told.
        var seen = TableRules()
        seen.unknown = ["checks"]
        seen.foreignKeys = [Compared.key(to: "customers", onDelete: nil)]
        let lost = try check(baselines, schema([shop("int", seen), notes], at: day(2), .mariadb, seesEverything: false))
        #expect(lost.counted == 0 && lost.problem == .rights && lost.unchecked?.count == 1 && lost.unchecked?.since == day(2))
        #expect(try baselines.drifts(of: profile).isEmpty)
        let wider = try check(baselines, schema([shop("bigint", seen), notes], at: day(3), .mariadb, seesEverything: false))
        #expect(wider.counted == 1 && wider.unchecked == nil)
    }

    @Test("Case 12: hidden checks are no drift for an account that never saw them, and an answer about such a table can be given again")
    func hiddenChecksOfAReadOnlyAccount() throws {
        let (_, baselines) = try make("mysql")
        var whole = TableRules()
        whole.constraints = [.init(name: "positive", kind: .check, definition: "id > 0")]
        try baselines.pin(schema([shop("int", whole)], at: day(1), .mariadb), from: .file(name: "staging"), for: profile, at: day(1))
        func current(_ type: String, _ number: Double, _ indexes: String...) -> SchemaSnapshot {
            var rules = TableRules()
            rules.indexes = indexes.map { TableRules.Index(name: $0, method: "btree", isUnique: false, parts: [.init("id")]) }
            rules.unknown = ["checks"]
            return schema([shop(type, rules)], at: day(number), .mariadb, seesEverything: false)
        }
        let same = try check(baselines, current("int", 2))
        #expect(same.counted == 0 && same.problem == .notRead(1) && same.unchecked?.count == 1)
        #expect(try baselines.drifts(of: profile).isEmpty)

        for (number, type) in [(3.0, "bigint"), (4, "decimal(20,0)")] {
            let changed = current(type, number, "by_id")
            let found = try check(baselines, changed)
            #expect(found.counted == 1 && found.accepted == 0)
            #expect(try baselines.baseline(of: profile)?.accepted == [])
            let answered = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(number))
            #expect(answered.check?.counted == 0 && answered.check?.accepted == 1)
            // A check that is dropped later cannot be seen, so the table stays
            // among those that were not checked.
            #expect(answered.check?.unchecked?.count == 1 && answered.check?.problem == .notRead(1))
        }
    }

    @Test("Case 12: a right that is granted keeps the answer about a table, unless it shows what nobody has seen", arguments: [("id > 0", 0), ("id > 1", 1)])
    func aGrantedRight(definition: String, counted: Int) throws {
        let (_, baselines) = try make("mysql")
        func table(_ definition: String?, _ indexes: String...) -> Object {
            var rules = TableRules()
            rules.indexes = indexes.map { TableRules.Index(name: $0, method: "btree", isUnique: false, parts: [.init("id")]) }
            if let definition { rules.constraints = [.init(name: "positive", kind: .check, definition: definition)] } else { rules.unknown = ["checks"] }
            return shop("int", rules)
        }
        try baselines.pin(schema([table("id > 0")], at: day(1), .mariadb), from: .file(name: "staging"), for: profile, at: day(1))
        let hidden = schema([table(nil, "by_id")], at: day(2), .mariadb, seesEverything: false)
        _ = try check(baselines, hidden)
        _ = try decide(baselines, .accept(try shown(baselines, hidden)), on: hidden, at: day(2))

        let told = try check(baselines, schema([table(definition, "by_id")], at: day(3), .mariadb))
        #expect(told.counted == counted && told.accepted == 1 - counted && told.problem == nil && told.unchecked == nil)
        // What was told since is part of the answer.
        let other = try check(baselines, schema([table("id > 2", "by_id")], at: day(4), .mariadb))
        #expect(other.counted == 1 && other.accepted == 0)
    }

    @Test("Case 12: a check that a granted right shows in a table the baseline does not have counts")
    func aGrantedRightToANewTable() throws {
        let (_, baselines) = try make("mysql")
        func log(_ constraints: [TableRules.Constraint], unknown: [String]? = nil) -> Object {
            Compared.table("log", [Compared.column("id")], rules: TableRules(constraints: constraints, unknown: unknown))
        }
        try baselines.pin(schema([notes], at: day(1), .mariadb), from: .file(name: "staging"), for: profile, at: day(1))
        let hidden = schema([notes, log([], unknown: ["checks"])], at: day(2), .mariadb, seesEverything: false)
        _ = try check(baselines, hidden)
        _ = try decide(baselines, .accept(try shown(baselines, hidden)), on: hidden, at: day(2))
        let positive = TableRules.Constraint(name: "positive", kind: .check, definition: "id > 0")
        let told = try check(baselines, schema([notes, log([positive])], at: day(3), .mariadb))
        #expect(told.counted == 1 && told.accepted == 0)
    }

    @Test("Case 12: a query that is told after a right was granted is compared with the baseline", arguments: [("SELECT 1 AS id", 0), ("SELECT 2 AS id", 1)])
    func aGrantedViewDefinition(query: String, counted: Int) throws {
        let (_, baselines) = try make("sqlserver")
        func view(_ query: String?, _ type: String) -> Object {
            Object(
                key: SchemaObjectKey(database: "dbo", name: "one", kind: "view"),
                definition: SchemaDefinition(columns: [Compared.column("id", type)], indexes: []),
                rules: TableRules(viewText: query, unknown: query == nil ? ["view_text"] : nil)
            )
        }
        try baselines.pin(schema([view("SELECT 1 AS id", "int")], at: day(1), .sqlserver), from: .file(name: "staging"), for: profile, at: day(1))
        let hidden = schema([view(nil, "bigint")], at: day(2), .sqlserver, seesEverything: false)
        _ = try check(baselines, hidden)
        _ = try decide(baselines, .accept(try shown(baselines, hidden)), on: hidden, at: day(2))
        let told = try check(baselines, schema([view(query, "bigint")], at: day(3), .sqlserver))
        #expect(told.counted == counted && told.accepted == 1 - counted && told.problem == nil)
    }

    @Test("Case 7: ignoring more while an accepted table is hidden keeps the answer, and ignoring less does not", arguments: [true, false])
    func whatIsIgnoredWhileATableIsHidden(isMore: Bool) throws {
        let (_, baselines) = try make("sqlserver")
        let first = schema([orders(), notes], at: day(1), .sqlserver)
        try baselines.pin(first, from: .now, for: profile, at: day(1))
        _ = try check(baselines, first)
        if !isMore { _ = try decide(baselines, .ignore([.comments]), on: first, at: day(1)) }
        let changed = schema([orders("by_id", comment: "Number"), notes], at: day(2), .sqlserver)
        _ = try check(baselines, changed)
        _ = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2))
        let hidden = schema([notes], at: day(3), .sqlserver, seesEverything: false)
        _ = try check(baselines, hidden)
        let choice: SchemaBaselines.Decision = isMore ? .ignore([.comments]) : .ignore([], again: [.comments])
        #expect(try decide(baselines, choice, on: hidden, at: day(3)).accepted.map(\.key.name) == ["orders"])
        let back = try check(baselines, schema([orders("by_id", comment: "Number"), notes], at: day(4), .sqlserver))
        #expect(back.counted == (isMore ? 0 : 1) && back.accepted == (isMore ? 1 : 0))
    }

    @Test("What an earlier version of the app wrote about an accepted table is still read")
    func anAnswerOfAnEarlierVersion() throws {
        let (store, baselines) = try make()
        try baselines.pin(schema([orders()], at: day(1)), from: .now, for: profile, at: day(1))
        let changed = schema([orders("by_id")], at: day(2))
        _ = try check(baselines, changed)
        let id = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2)).id
        try store.updateSchemaBaseline(profileID: profile, id: id) { record -> SchemaDriftMove? in
            record.acceptedJSON = record.acceptedJSON.replacingOccurrences(of: #""ignored":[],"#, with: "")
            return nil
        }
        let old = try #require(try baselines.baseline(of: profile)?.accepted.first)
        #expect(old.ignored == nil && old.state != nil)
        #expect(try check(baselines, changed).accepted == 1)
    }

    @Test("Case 13: a dropped table is told beside a schema that is not recorded any more, also after a failed pass")
    func aDroppedTableBesideAnUnrecordedSchema() throws {
        let (_, baselines) = try make("sqlserver")
        let log = Compared.table("log", in: "audit", [Compared.column("id")])
        try baselines.pin(schema([orders(), notes, log], at: day(1), .sqlserver, seesEverything: false), from: .now, for: profile, at: day(1))
        func narrow(_ objects: [Object], _ number: Double) -> SchemaSnapshot {
            var snapshot = schema(objects, at: day(number), .sqlserver, seesEverything: false)
            snapshot.limitedTo = ["public"]
            return snapshot
        }
        let before = try check(baselines, narrow([orders(), notes], 2))
        #expect(before.problem == .schemas(["audit"]) && before.unchecked == nil)
        let found = try check(baselines, narrow([orders()], 3))
        #expect(found.problem == .schemas(["audit"]) && found.counted == 0)
        #expect(found.unchecked?.count == 1 && found.unchecked?.since == day(3))
        try baselines.noteFailure(.connectionFailed, of: profile, at: day(4))
        let failed = try #require(try baselines.baseline(of: profile)?.check)
        #expect(failed.problem == .failed(code: "connection_failed") && failed.unchecked == found.unchecked)
        #expect(try check(baselines, narrow([orders(), notes], 5)).unchecked == nil)
    }

    @Test("Case 12: a table that is dropped after a right was lost is told, with the check that missed it")
    func aDroppedTableAfterALostRight() throws {
        let (_, baselines) = try make("sqlserver")
        let first = schema([orders(), notes], at: day(1), .sqlserver)
        try baselines.pin(first, from: .now, for: profile, at: day(1))
        _ = try check(baselines, first)
        let lost = try check(baselines, schema([orders(), notes], at: day(2), .sqlserver, seesEverything: false))
        #expect(lost.problem == .rights && lost.unchecked == nil)
        for number in [3.0, 4] {
            let found = try check(baselines, schema([orders()], at: day(number), .sqlserver, seesEverything: false))
            #expect(found.problem == .rights && found.unchecked?.count == 1 && found.unchecked?.since == day(3))
        }
        // As many, and others.
        let other = try check(baselines, schema([notes], at: day(5), .sqlserver, seesEverything: false))
        #expect(other.unchecked?.count == 1 && other.unchecked?.since == day(5))
    }

    @Test("An answer about a table that is in neither schema any more does not stay for good")
    func anAcceptedTableIsDropped() throws {
        let (_, baselines) = try make("sqlserver")
        let first = schema([orders()], at: day(1), .sqlserver, seesEverything: false)
        try baselines.pin(first, from: .now, for: profile, at: day(1))
        let added = schema([orders(), notes], at: day(2), .sqlserver, seesEverything: false)
        _ = try check(baselines, added)
        _ = try decide(baselines, .accept(try shown(baselines, added)), on: added, at: day(2))
        let dropped = try check(baselines, schema([orders()], at: day(3), .sqlserver, seesEverything: false))
        #expect(dropped.accepted == 0 && dropped.problem == nil)
        #expect(try check(baselines, schema([orders(), notes], at: day(4), .sqlserver, seesEverything: false)).counted == 1)
    }

    @Test("The definition of an accepted table is kept only where the schema is recorded")
    func theStateOfAnAcceptedTable() throws {
        let (_, baselines) = try make()
        let baseline = try baselines.pin(schema([orders()], at: day(1)), from: .now, for: profile, at: day(1))
        var changed = schema([orders("by_id")], at: day(2))
        let pinned = try baselines.schema(of: baseline)
        for (origin, isKept) in [(SchemaSnapshot.Origin.history, true), (.server, false)] {
            changed.origin = origin
            let comparison = try SchemaComparison(source: pinned, target: changed)
            let entry = try #require(comparison.entries.first)
            let answer = SchemaBaselines.accepted(entry, in: comparison)
            #expect((answer.state != nil) == isKept && answer.sawEverything == true)
        }
    }

    // MARK: Two windows

    @Test("Two windows: the later of two states of a baseline is the one with the later reading, or the later attempt")
    func theLaterState() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([orders(), notes], at: day(1)), from: .now, for: profile, at: day(1))
        _ = try check(baselines, ofTheFirst)
        let first = try #require(try baselines.baseline(of: profile))
        let marks = try shown(baselines, ofTheFirst)
        let answered = try decide(baselines, .accept(marks), on: ofTheFirst, at: day(9))
        #expect(!first.isNewer(than: answered) && !answered.isNewer(than: first))
        // Read later, by a clock that is behind.
        _ = try check(baselines, ofTheSecond)
        let second = try #require(try baselines.baseline(of: profile))
        #expect(second.isNewer(than: answered) && !answered.isNewer(than: second))
        try baselines.noteFailure(.connectionFailed, of: profile, at: day(4))
        let failed = try #require(try baselines.baseline(of: profile))
        #expect(failed.isNewer(than: second) && !second.isNewer(than: failed))
    }

    /// Two windows read one difference and then two, on a connection whose
    /// schema is not recorded. The clock of the first is ahead.
    private var ofTheFirst: SchemaSnapshot { schema([orders("by_id"), notes], at: day(9)) }
    private var ofTheSecond: SchemaSnapshot { schema([orders("by_id")], at: day(3)) }

    @Test("Two windows: an answer about an older reading leaves the result of the newer one as it is")
    func anAnswerAboutAnOlderReading() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([orders(), notes], at: day(1)), from: .now, for: profile, at: day(1))
        #expect(try check(baselines, ofTheFirst).counted == 1)
        let first = try #require(try baselines.baseline(of: profile))
        let marks = try shown(baselines, ofTheFirst)
        #expect(try check(baselines, ofTheSecond).counted == 2)
        let newer = try baselines.baseline(of: profile)
        #expect(throws: SchemaBaselines.Refusal.outdated) {
            try baselines.check(ofTheFirst, since: first, deciding: .accept(marks), at: day(9))
        }
        // Nor does a failure of a reading that began before the newer one.
        try baselines.noteFailure(DriverError.connectionLost("gone"), since: first, at: day(9))
        #expect(try baselines.baseline(of: profile) == newer)
        #expect(try baselines.drifts(of: profile).map(\.endedAt) == [nil])
    }

    @Test("Two windows: a reading that began before an answer keeps the answer")
    func aReadingAfterAnAnswer() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([orders(), notes], at: day(1)), from: .now, for: profile, at: day(1))
        #expect(try check(baselines, ofTheFirst).counted == 1)
        let start = try #require(try baselines.baseline(of: profile))
        let marks = try shown(baselines, ofTheFirst)
        #expect(try decide(baselines, .accept(marks), on: ofTheFirst, at: day(9)).check?.counted == 0)
        let found = try baselines.check(ofTheSecond, since: start, at: day(3))
        #expect(found.check?.counted == 1 && found.accepted.map(\.key.name) == ["orders"])
    }

    @Test("An answer that is saved while a check compares is not lost")
    func anAnswerDuringACheck() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([orders(), notes], at: day(1)), from: .now, for: profile, at: day(1))
        let changed = schema([orders("by_id"), notes], at: day(2))
        _ = try check(baselines, changed)
        let marks = try shown(baselines, changed)
        var rounds = 0
        let found = try baselines.settle(profile, of: nil, nil, at: day(3)) { _, _ in
            rounds += 1
            if rounds == 1 {
                _ = try decide(baselines, .accept(marks), on: changed, at: day(3))
                _ = try decide(baselines, .ignore([.comments]), on: changed, at: day(3))
            }
            return SchemaBaselines.Reading(schema: changed, revision: nil)
        }
        #expect(rounds == 2 && found?.check?.counted == 0)
        #expect(found?.accepted.map(\.key.name) == ["orders"] && found?.ignored == [.comments])
    }

    @Test("A check that ends while an answer is worked out is not overwritten")
    func aCheckDuringAnAnswer() throws {
        let (_, baselines) = try make()
        let baseline = try baselines.pin(schema([orders(), notes], at: day(1)), from: .now, for: profile, at: day(1))
        let older = schema([orders("by_id"), notes], at: day(9))
        let newer = schema([orders("by_id")], at: day(3))
        _ = try check(baselines, older)
        let marks = try shown(baselines, older)
        var rounds = 0
        let found = try baselines.settle(profile, of: baseline.id, .accept(marks), at: day(4)) { _, _ in
            rounds += 1
            guard rounds == 1 else { return SchemaBaselines.Reading(schema: newer, revision: nil) }
            _ = try check(baselines, newer)
            return SchemaBaselines.Reading(schema: older, revision: nil)
        }
        #expect(rounds == 2 && found?.check?.counted == 1 && found?.check?.accepted == 1)
        #expect(found?.check?.at == day(3) && found?.readings == 2)
        #expect(try baselines.drifts(of: profile).map(\.endedAt) == [nil])
    }

    // MARK: Times, and what cannot be read

    @Test("Case 3: a schema that was read before the baseline was pinned differs from the pinning on")
    func aDriftBeginsWithItsBaseline() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([orders("by_id")], at: day(0)), from: .file(name: "shop"), for: profile, at: day(5))
        let current = schema([orders()], at: day(1))
        #expect(try check(baselines, current).counted == 1)
        #expect(try baselines.drifts(of: profile).map(\.beganAt) == [day(5)])
        let marks = try shown(baselines, current)
        _ = try decide(baselines, .accept(marks), on: current, at: day(6))
        _ = try decide(baselines, .countAgain(marks.map(\.key)), on: current, at: day(7))
        let drifts = try baselines.drifts(of: profile)
        #expect(drifts.map(\.beganAt) == [day(7), day(5)] && drifts.map(\.endedAt) == [nil, day(6)])
    }

    @Test("Case 11: a baseline that cannot be read is told apart from none, and is not replaced")
    func anUnreadableBaseline() throws {
        let (store, baselines) = try make()
        func pin(_ source: String) throws -> UUID {
            let record = SchemaBaselineRecord(
                profileID: profile, sourceJSON: source, takenAt: day(1), pinnedAt: day(1), settingsJSON: "[]", acceptedJSON: "[]"
            )
            try store.pinSchemaBaseline(record, copy: "{}")
            return record.id
        }
        #expect(try baselines.baseline(of: profile) == nil)
        // The values are fine, and the copy is damaged.
        _ = try pin(try SchemaBaseline.json(SchemaBaseline.Source.now))
        let found = try check(baselines, schema([orders()], at: day(2)))
        #expect(found.problem == .unreadable && found.finishedAt == nil)

        let id = try pin(#"{"ofALaterVersion":{}}"#)
        #expect(throws: SchemaBaselines.Refusal.unreadable) { try baselines.baseline(of: profile) }
        #expect(throws: SchemaBaselines.Refusal.unreadable) {
            try baselines.pin(schema([orders()], at: day(3)), from: .now, for: profile, at: day(3))
        }
        #expect(try store.schemaBaseline(profileID: profile)?.id == id)
        try baselines.remove(of: profile, at: day(4))
        #expect(try baselines.baseline(of: profile) == nil)
    }

    @Test("Cases 4 and 13: only schemas that are recorded are taken, and one that no longer is does not match")
    func aSchemaThatIsNotRecorded() throws {
        let (store, baselines) = try make()
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["public"], now: day(0))
        let listed = SchemaListedObject(database: "public", name: "orders", kind: "table", fingerprint: "a")
        _ = try store.applySchemaListing(profileID: profile, objects: [listed], relations: [], now: day(1))
        try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = day(1) }
        let audit = Compared.table("log", in: "audit", [Compared.column("id")])
        let staging = schema([orders(), audit], at: day(1))
        let baseline = try baselines.pin(staging, from: .connection(name: "Staging"), for: profile, at: day(1))
        #expect(try baselines.schema(of: baseline).objects.map(\.key.name) == ["orders"])
        var narrow = schema([orders()], at: day(2))
        narrow.limitedTo = ["public"]
        #expect(try check(baselines, narrow).problem == nil)
        narrow = schema([], at: day(3))
        narrow.limitedTo = ["audit"]
        #expect(try check(baselines, narrow).problem == .schemas(["public"]))
        #expect(throws: SchemaBaselines.Refusal.noSharedSchema(["audit"])) {
            try baselines.pin(schema([audit], at: day(4)), from: .file(name: "audit"), for: profile, at: day(4))
        }
    }

    @Test("Case 2: a date between two checks gives the schema of the first, and the baseline says so")
    func aDateBetweenTwoChecks() throws {
        let (_, baselines) = try make()
        var past = schema([orders()], at: day(2))
        past.unchecked = RecordedSchemaSpan(from: day(1), to: day(3))
        #expect(try baselines.pin(past, from: .recorded, for: profile, at: day(4)).takenAt == day(1))
    }

    @Test("Case 18: what the baseline does not hold is told, not counted")
    func aFactTheBaselineLacksIsNotCounted() throws {
        let (_, baselines) = try make()
        var old = orders()
        old.unrecorded = ["indexes", "constraints"]
        let baseline = try baselines.pin(schema([old], at: day(1)), from: .recorded, for: profile, at: day(2))
        #expect(try baselines.schema(of: baseline).objects.map(\.unrecorded) == [["indexes", "constraints"]])
        let found = try check(baselines, schema([orders("by_id")], at: day(3)))
        #expect(found.counted == 0 && found.problem == nil && !found.isSure)
        // The other way round it is the reading that is not whole.
        try baselines.pin(schema([orders()], at: day(3)), from: .now, for: profile, at: day(3))
        #expect(try check(baselines, schema([old], at: day(4))).problem == .notRead(1))
    }

    // MARK: Comments of tables

    enum Copy: CaseIterable { case present, point, file }

    /// `orders`, `notes` and a new table `log`, as they are read once comments
    /// of tables are.
    private func described(_ orders: Object, _ log: Object, isGiven: Bool = true) -> [Object] {
        [
            Compared.described(orders, isGiven ? "Orders of the shop" : nil, isUnknown: !isGiven), Compared.described(notes, ""),
            Compared.described(log, isGiven ? "What happened" : nil, isUnknown: !isGiven),
        ]
    }

    /// The baseline and what was accepted are of a version of the app that did
    /// not read comments of tables. A schema that is not recorded is accepted
    /// without a copy of it, so there the mark alone decides.
    @Test("What was accepted before comments of tables were read stays so", arguments: [SchemaSnapshot.Origin.history, .server], Copy.allCases)
    func baselineOfAnEarlierVersionHasNoDrift(origin: SchemaSnapshot.Origin, copy: Copy) throws {
        let (store, baselines) = try make()
        func read(_ objects: [Object], _ number: Double) -> SchemaSnapshot {
            var snapshot = schema(objects, at: day(number))
            snapshot.origin = origin
            return snapshot
        }
        try pin(read([orders(), notes], 1), as: copy, without: "comment", in: baselines, store)
        let log = Compared.table("log", [Compared.column("id")])
        // One that changed and one that is new.
        let changed = read([orders("by_id"), notes, log], 2)
        #expect(try check(baselines, changed).counted == 2)
        let accepted = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2))
        #expect(accepted.check?.counted == 0 && accepted.check?.accepted == 2)
        #expect(accepted.accepted.allSatisfy { ($0.state != nil) == (origin == .history) })
        func marks(_ all: [SchemaBaseline.Accepted]) -> [String: String] {
            Dictionary(all.map { ($0.key.name, $0.mark) }, uniquingKeysWith: { first, _ in first })
        }

        for (number, isGiven) in [(3.0, true), (4, false), (5, true)] {
            let found = try check(baselines, read(described(orders("by_id"), log, isGiven: isGiven), number))
            #expect(found.counted == 0 && found.accepted == 2 && found.problem == nil && found.isSure && found.unchecked == nil)
            #expect(try marks(#require(try baselines.baseline(of: profile)).accepted) == marks(accepted.accepted))
        }
        // Any other change counts as before.
        #expect(try check(baselines, read(described(orders("by_id", "again"), log), 6)).counted == 1)
        let wider = Compared.table("log", [Compared.column("id"), Compared.column("note", "text")])
        #expect(try check(baselines, read(described(orders("by_id", "again"), wider), 7)).counted == 2)
    }

    /// - Parameter key: that a file of an earlier version of the app does not
    ///   have.
    private func pin(_ first: SchemaSnapshot, as copy: Copy, without key: String, in baselines: SchemaBaselines, _ store: BerryStore) throws {
        switch copy {
        case .present: try baselines.pin(first, from: .now, for: profile, at: day(1))
        case .point:
            let points = SchemaPoints(store: store)
            let point = try points.add(first, for: profile, name: "Before", note: "")
            try baselines.pin(try points.schema(of: point.id), from: .recorded, for: profile, at: day(1))
        case .file:
            let data = try SchemaFile.data(of: first)
            #expect(!String(decoding: data, as: UTF8.self).contains(key))
            try baselines.pin(try SchemaFile.snapshot(from: data), from: .file(name: "shop"), for: profile, at: day(1))
        }
    }

    /// The mark of what was accepted would be another one with the release in
    /// it, for every view at once.
    @Test("What was accepted before the release of a query was read stays so", arguments: [SchemaSnapshot.Origin.history, .server], Copy.allCases)
    func theReleaseOfAQueryIsNoDrift(origin: SchemaSnapshot.Origin, copy: Copy) throws {
        let (store, baselines) = try make()
        func read(_ limit: Int, _ release: String?, _ number: Double) -> SchemaSnapshot {
            let query = " SELECT id\n   FROM public.orders\n  WHERE id > "
            var snapshot = schema(
                [Compared.view("big", query + "\(limit);", release: release), Compared.view("all", query + "0;", release: release)], at: day(number)
            )
            snapshot.origin = origin
            return snapshot
        }
        try pin(read(1, nil, 1), as: copy, without: "view_release", in: baselines, store)
        let changed = read(2, nil, 2)
        #expect(try check(baselines, changed).counted == 1)
        let accepted = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2))
        #expect(accepted.check?.counted == 0 && accepted.check?.accepted == 1)
        for (number, release) in [(3.0, "14"), (4, "16"), (5, nil)] as [(Double, String?)] {
            let found = try check(baselines, read(2, release, number))
            #expect(found.counted == 0 && found.accepted == 1 && found.problem == nil, "\(release ?? "none")")
        }
        #expect(try check(baselines, read(3, "16", 6)).counted == 1)
    }

    /// The rules of a recorded connection can still be of an earlier version of
    /// the app when the baseline is not. A comment that turns out to be another
    /// than in the baseline was not shown when the difference was accepted.
    @Test("A comment that is read after an answer counts only if it is another than in the baseline", arguments: [("A", 0), ("B", 1)])
    func aTableCommentIsReadAfterAnAnswer(comment: String, counted: Int) throws {
        let (_, baselines) = try make()
        let log = Compared.table("log", [Compared.column("id")])
        let first = schema([Compared.described(orders(), "A"), Compared.described(notes, "")], at: day(1))
        try baselines.pin(first, from: .now, for: profile, at: day(1))
        let changed = schema([orders("by_id"), notes, log], at: day(2))
        #expect(try check(baselines, changed).counted == 2)
        let answered = try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2))
        #expect(answered.check?.counted == 0 && answered.check?.accepted == 2)
        // The baseline tells nothing of `log`, so its comment changes nothing.
        let told = [Compared.described(orders("by_id"), comment), Compared.described(notes, ""), Compared.described(log, "What happened")]
        let found = try check(baselines, schema(told, at: day(3)))
        #expect(found.counted == counted && found.accepted == 2 - counted)
    }

    @Test("Another comment of a table counts beside a baseline that has them, unless comments are ignored")
    func anotherTableCommentCounts() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([Compared.described(notes, "A")], at: day(1)), from: .now, for: profile, at: day(1))
        #expect(try check(baselines, schema([Compared.described(notes, "A")], at: day(1))).counted == 0)
        let changed = schema([Compared.described(notes, "B")], at: day(2))
        #expect(try check(baselines, changed).counted == 1)
        #expect(try decide(baselines, .accept(try shown(baselines, changed)), on: changed, at: day(2)).check?.counted == 0)
        let again = schema([Compared.described(notes, "C")], at: day(3))
        #expect(try check(baselines, again).counted == 1)
        #expect(try decide(baselines, .ignore([.comments]), on: again, at: day(3)).check?.counted == 0)
    }

    @Test("Case 19: the schema of another engine is refused before anything is replaced")
    func anotherEngineIsRefused() throws {
        let (_, baselines) = try make()
        let baseline = try baselines.pin(schema([orders()], at: day(1)), from: .now, for: profile, at: day(1))
        #expect(throws: SchemaBaselines.Refusal.anotherEngine(.mysql, .postgres)) {
            try baselines.pin(schema([orders()], at: day(2), .mysql), from: .file(name: "shop"), for: profile, at: day(2))
        }
        #expect(throws: SchemaBaselines.Refusal.empty) {
            try baselines.pin(schema([], at: day(2)), from: .file(name: "shop"), for: profile, at: day(2))
        }
        #expect(try baselines.baseline(of: profile)?.id == baseline.id)
    }

    @Test("Case 7: ignoring more keeps what was accepted, and ignoring less counts what nobody has seen")
    func whatIsIgnoredIsKept() throws {
        let (_, baselines) = try make()
        try baselines.pin(schema([orders(), notes], at: day(1)), from: .now, for: profile, at: day(1))
        let changed = schema([orders("by_id", comment: "Number"), notes], at: day(2))
        func counted(_ decision: SchemaBaselines.Decision) throws -> Int? {
            try decide(baselines, decision, on: changed, at: day(2)).check?.counted
        }
        #expect(try counted(.accept(try shown(baselines, changed))) == 0)
        #expect(try counted(.ignore([.comments])) == 0)
        #expect(try baselines.baseline(of: profile)?.ignored == [.comments])
        #expect(try counted(.ignore([], again: [.comments])) == 1)
    }

    @Test("Cases 2 and 21: a copy of a recorded state keeps the short form of its types")
    func aCopyKeepsBothFormsOfAType() throws {
        let (_, baselines) = try make("sqlserver")
        var exact = Compared.table("orders", in: "dbo", [Compared.column("name", "nvarchar(40)")])
        exact.listed = SchemaDefinition(columns: [Compared.column("name", "nvarchar")], indexes: [])
        let first = schema([exact], at: day(1), .sqlserver)
        let baseline = try baselines.pin(first, from: .recorded, for: profile, at: day(1))
        #expect(try baselines.schema(of: baseline).objects == [exact])
        #expect(try check(baselines, first).counted == 0)
        var wide = Compared.table("orders", in: "dbo", [Compared.column("name", "nvarchar(80)")])
        wide.listed = exact.listed
        #expect(try check(baselines, schema([wide], at: day(2), .sqlserver)).counted == 1)
    }
}

@Suite("Check of the baseline after a pass")
struct SchemaBaselineHarvestTests {
    private let profile = UUID()
    private let first = TableRef(database: "shop", name: "t0")
    private let checked = TableRules(constraints: [.init(name: "positive", kind: .check, definition: "id > 0")])

    @Test("Cases 1, 5, 6 and 11: every pass is followed by its check, whatever became of it")
    func aPassIsFollowedByItsCheck() async throws {
        let store = try BerryStore(path: ":memory:")
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        let baselines = SchemaBaselines(store: store)
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        await fake.gate.open()
        let checks = Landings()
        let clock = ManualClock()
        let coordinator = HarvestCoordinator(
            store: store, introspector: { _ in fake }, onBaselineChecked: { _ in await checks.add() }, now: { clock.now }
        )
        func pass(_ reason: HarvestReason = .userAction) async throws -> SchemaBaseline.Check? {
            clock.advance(by: 3_600)
            _ = await coordinator.request(reason, for: profile)
            await coordinator.waitUntilIdle(profileID: profile)
            return try baselines.baseline(of: profile)?.check
        }
        _ = try await pass()
        // Without a baseline nothing is checked.
        #expect(await checks.count == 0)
        try baselines.pin(baselines.recordedWhole(profile), from: .now, for: profile, at: clock.now)
        let clean = try await pass()
        #expect(clean?.counted == 0 && clean?.problem == nil && clean?.at == clock.now)
        #expect(await checks.count == 1)

        // Only the rules tell of it.
        fake.rules = [first: checked]
        let drifted = try await pass(.ownDDL)
        #expect(drifted?.counted == 1 && drifted?.at == clock.now)
        let began = clock.now

        // The pass itself fails, and then only its reading of rules.
        fake.catalog.tokenError = DriverError.connectionLost("gone")
        let lost = try await pass()
        #expect(lost?.counted == 1 && lost?.problem == .failed(code: "connection_failed"))
        #expect(throws: SchemaBaselines.Refusal.notWhole(.connectionFailed)) { try baselines.recordedWhole(profile) }
        fake.catalog.tokenError = nil
        fake.failure = DriverError.queryFailed(message: "boom", code: nil)
        let half = try await pass()
        #expect(half?.counted == 1 && half?.problem == .failed(code: "introspection_failed"))

        fake.failure = nil
        fake.rules = [:]
        let reverted = try await pass()
        #expect(reverted?.counted == 0 && reverted?.problem == nil)
        let drift = try #require(try baselines.drifts(of: profile).first)
        #expect(drift.beganAt == began && drift.endedAt == clock.now && drift.reason == .matched)

        // Nothing changed: only the time of the check moves.
        fake.catalog.token = "v1"
        _ = try await pass(.ownDDL)
        let again = try await pass(.ownDDL)
        #expect(again?.counted == 0 && again?.finishedAt == clock.now)
        #expect(await checks.count == 7)
    }

    @Test("Case 11: what a stopped pass recorded is compared by the next one, which finds nothing new itself")
    func aStoppedPassIsMadeUpFor() async throws {
        let store = try BerryStore(path: ":memory:")
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        let baselines = SchemaBaselines(store: store)
        let fake = RulesIntrospector()
        fake.catalog.seed(tables: 2)
        fake.catalog.relations = []
        await fake.gate.open()
        let clock = ManualClock()
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in fake }, now: { clock.now })
        func pass() async throws -> SchemaBaseline.Check? {
            clock.advance(by: 3_600)
            _ = await coordinator.request(.ownDDL, for: profile)
            await coordinator.waitUntilIdle(profileID: profile)
            return try baselines.baseline(of: profile)?.check
        }
        _ = try await pass()
        try baselines.pin(baselines.recordedWhole(profile), from: .now, for: profile, at: clock.now)
        let clean = try await pass()
        #expect(clean?.counted == 0 && clean?.problem == nil)

        // The other table is dropped, and the pass that lists the rest stops
        // before its check.
        fake.catalog.summaries.removeAll { $0.ref != first }
        let left = fake.catalog.summaries.map {
            SchemaListedObject(database: $0.ref.database, name: $0.ref.name, kind: $0.kind.rawValue, fingerprint: $0.fingerprint)
        }
        _ = try store.applySchemaListing(profileID: profile, objects: left, relations: [], now: clock.now)
        let next = try await pass()
        #expect(next?.counted == 1 && next?.at == clock.now)
    }

    @Test("Case 10: a copy to pin is read only while no pass of another window writes the schema")
    func aCopyWaitsForThePass() async throws {
        let gate = HarvestPassGate()
        let coordinator = HarvestCoordinator(
            store: try BerryStore(path: ":memory:"), introspector: { _ in RulesIntrospector() }, passGate: gate
        )
        let id = profile
        try await gate.enter(profileID: id)
        let reading = Task { try await coordinator.betweenPasses(of: id) { 7 } }
        try await waitUntil { await gate.waitingCount == 1 }
        await gate.leave(profileID: id)
        let copy = try await reading.value
        #expect(copy == 7)
        // The place is given back, also after an error.
        let refused = Task { try await coordinator.betweenPasses(of: id) { () throws -> Int in throw SchemaBaselines.Refusal.empty } }
        let failure = await refused.result
        #expect(throws: SchemaBaselines.Refusal.empty) { try failure.get() }
        let again = try await coordinator.betweenPasses(of: id) { 8 }
        #expect(again == 8)
    }

    @Test("Case 11: waiting for a profile without a pass returns at once")
    func nothingToWaitFor() async throws {
        let coordinator = HarvestCoordinator(store: try BerryStore(path: ":memory:"), introspector: { _ in RulesIntrospector() })
        let returned = Landings()
        let id = profile
        let waiting = Task {
            await coordinator.waitUntilIdle(profileID: id)
            await coordinator.cancel(profileID: id)
            await returned.add()
        }
        try await waitUntil { await returned.count == 1 }
        waiting.cancel()
    }
}
