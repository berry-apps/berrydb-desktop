import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Rows of a relationship that were counted before")
struct KeptRelationshipsTests {
    private let profile = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example.com", port: 5432, database: "shop")

    private func makeStore() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.save(profile)
        return store
    }

    private func measurements(_ store: BerryStore, on host: String = "db.example.com") -> Measurements {
        var place = profile
        place.host = host
        return Measurements(store: store, profileID: profile.id, catalog: "shop", placeFingerprint: place.placeFingerprint(database: "shop"))
    }

    /// `orders.customer_id` with the type `column`, which `foreignKeys` can
    /// declare, and `customers` and `clients` with the key `id`.
    private static func shop(
        column: String = "integer", key: String = "integer", more: [SchemaDefinition.Column] = [], foreignKeys: [TableRules.ForeignKey] = [],
        unknown: [String]? = nil
    ) -> SchemaSnapshot {
        Compared.snapshot(.postgres, [
            Compared.table("customers", [Compared.column("id", key, key: true)]),
            Compared.table("clients", [Compared.column("id", key: true)]),
            Compared.table(
                "orders", [Compared.column("id", key: true), Compared.column("customer_id", column, nullable: true)] + more,
                rules: TableRules(foreignKeys: foreignKeys, unknown: unknown)
            ),
        ])
    }

    private static func foreignKey(to target: String = "customers") -> TableRules.ForeignKey {
        var key = TableRules.ForeignKey(columns: ["customer_id"], referencedColumns: ["id"])
        (key.name, key.referencedSchema, key.referencedTable) = ("orders_customer", "public", target)
        return key
    }

    private static func subject(_ target: String = "customers") -> RelationshipSubject {
        RelationshipSubject(
            table: SchemaObjectKey(database: "public", name: "orders", kind: "table"), columns: ["customer_id"],
            target: RelationshipTarget(table: TableRef(database: "public", name: target), columns: ["id"])
        )
    }

    /// Keeps what a check of `subject` counted, as its screen does.
    private func keep(
        _ subject: RelationshipSubject = Self.subject(), rows: Int64 = 100, empty: Int64 = 10, withoutParent: Int64, _ count: Evidence.Count = .exact,
        minute: Double, of schema: SchemaSnapshot = Self.shop(), in measurements: Measurements
    ) throws {
        let asked = RelationshipRows(subject, in: schema), reading = try #require(asked.reading)
        let evidence = Evidence(count: count, source: .query, readAt: Date(timeIntervalSince1970: minute * 60), rowsRead: rows)
        let numbers = reading.measures.compactMap { measure -> ReadingResult.Number? in
            let value: Int64
            switch measure {
            case .rows: value = rows
            case .filled: value = rows - empty
            case .withoutParent: value = withoutParent
            case .longest: value = 8
            case .values: return nil
            }
            return ReadingResult.Number(measure: measure, value: value, evidence: evidence)
        }
        let isKept = try measurements.keep(
            ReadingResult(numbers: numbers, rowsRead: rows, isOver: true), of: reading, columns: [], marks: asked.marks
        )
        #expect(isKept)
    }

    /// A later count of the table takes the place of the number of rows, and is
    /// not mixed with what the check found.
    @Test func aCheckHasTheNumbersOfItsOwnReading() throws {
        let measurements = self.measurements(try makeStore()), orders = TableRef(database: "public", name: "orders")
        try keep(withoutParent: 3, minute: 1, in: measurements)
        let later = Evidence(count: .exact, source: .query, readAt: Date(timeIntervalSince1970: 120), rowsRead: 900)
        try measurements.keep(
            ReadingResult(numbers: [.init(measure: .rows, value: 900, evidence: later)], rowsRead: 900, isOver: true),
            of: TableReading(table: orders, measures: [.rows]), columns: []
        )
        let found = try measurements.relationships(in: Self.shop())
        #expect(found.map(\.subject) == [Self.subject()])
        let check = try #require(found.first?.checks.first)
        #expect(found.first?.checks.count == 1)
        #expect(check.rows == 100 && check.empty == 10 && check.withoutParent == 3 && check.declaration == .notDeclared)
        #expect(check.evidence.count == .exact && check.evidence.readAt == Date(timeIntervalSince1970: 60))
        #expect(found.first?.marks?.change(since: check.marks) == nil && check.marks != nil)
    }

    /// The same column was compared with another table since, which left its own
    /// number of rows with a value.
    @Test func whatALaterCheckReplacedIsNotTaken() throws {
        let measurements = self.measurements(try makeStore())
        try keep(withoutParent: 0, minute: 1, in: measurements)
        try keep(Self.subject("clients"), rows: 200, empty: 50, withoutParent: 7, minute: 2, in: measurements)
        let found = try measurements.relationships(in: Self.shop())
        #expect(Set(found.map(\.subject)) == [Self.subject(), Self.subject("clients")])
        let first = try #require(found.first { $0.subject == Self.subject() }?.checks.first)
        #expect(first.rows == 100 && first.withoutParent == 0 && first.empty == nil)
        // Zero could be of rows without a value alone.
        #expect(RelationshipWords.lines(first, in: .english)[0].hasSuffix("Only rows with a value in the column were compared."))
        let second = try #require(found.first { $0.subject == Self.subject("clients") }?.checks.first)
        #expect(second.rows == 200 && second.withoutParent == 7 && second.empty == 50)
    }

    /// A count is of the tables as they are until one of them changes. Without
    /// a mark of both it is not known.
    @Test func aCountIsCurrentUntilATableChanges() throws {
        typealias Marks = RelationshipCheck.Marks
        func isCurrent(_ now: Marks?, _ then: Marks?) -> Bool? {
            let subject = Self.subject(), check = RelationshipCheck(key: subject.key, rows: 1, evidence: Evidence(count: .exact), marks: then)
            return KeptRelationship(subject: subject, checks: [check], marks: now).isCurrent(check)
        }
        let now = Marks(own: "a", target: "b")
        #expect(isCurrent(now, now) == true)
        #expect(isCurrent(now, Marks(own: "c", target: "b")) == false && isCurrent(now, Marks(own: "a", target: "c")) == false)
        // What changed counts, also where nothing is known of the other table.
        #expect(isCurrent(now, Marks(own: "c", target: nil)) == false)
        for (one, other) in [(nil, now), (now, nil), (now, Marks(own: "a", target: nil)), (Marks(own: nil, target: "b"), now)] as [(Marks?, Marks?)] {
            #expect(isCurrent(one, other) == nil)
        }
        let half = Marks(own: "a", target: nil)
        #expect(isCurrent(half, half) == nil)
    }

    @Test func aPartTakesThePlaceOfTheWholeOnlyWhenItDisprovesIt() throws {
        func shown(whole: Int64, at minute: Double = 1, part: Int64, _ count: Evidence.Count) throws -> RelationshipCheck? {
            let measurements = self.measurements(try makeStore())
            try keep(rows: 100, withoutParent: whole, minute: minute, in: measurements)
            try keep(rows: 40, withoutParent: part, count, minute: 2, in: measurements)
            let checks = try measurements.relationships(in: Self.shop()).flatMap(\.checks)
            #expect(checks.count == (minute < 2 ? 2 : 1))
            return RelationshipCheck.shown(of: checks)
        }
        for count in [Evidence.Count.atLeast, .sample] {
            #expect(try shown(whole: 0, part: 0, count)?.rows == 100)
            #expect(try shown(whole: 3, part: 1, count)?.rows == 100)
            #expect(try shown(whole: 3, part: 3, count)?.rows == 100)
            for (whole, part) in [(0, 1), (3, 5)] as [(Int64, Int64)] {
                let disproved = try #require(try shown(whole: whole, part: part, count))
                #expect(disproved.rows == 40 && disproved.withoutParent == part && disproved.evidence.count == count)
                let found = count == .atLeast ? "at least \(part), found in the 40 rows that were read" : "\(part) of the 40 that were read"
                #expect(RelationshipWords.lines(disproved, in: .english)[0].hasPrefix(
                    "Rows without a match in customers: \(found). The other rows were not read."
                ))
                // An older part says nothing about what was read after it.
                #expect(try shown(whole: whole, at: 3, part: part, count)?.rows == 100)
            }
        }
    }

    @Test func theLastOfItsKindIsShown() {
        func check(_ rows: Int64, _ withoutParent: Int64?, _ count: Evidence.Count, minute: Double?) -> RelationshipCheck {
            let readAt = minute.map { Date(timeIntervalSince1970: $0 * 60) }
            return RelationshipCheck(
                key: Self.subject().key, rows: rows, withoutParent: withoutParent, evidence: Evidence(count: count, source: .query, readAt: readAt)
            )
        }
        let now = Date(timeIntervalSince1970: 600)
        func rows(_ checks: [RelationshipCheck]) -> Int64? { RelationshipCheck.shown(of: checks, now: now)?.rows }
        #expect(rows([]) == nil)
        #expect(rows([check(1, 0, .sample, minute: 2), check(2, 0, .atLeast, minute: 1)]) == 1)
        #expect(rows([check(1, 0, .exact, minute: 2), check(2, 0, .exact, minute: 3)]) == 2)
        // Of one time the later in the list.
        #expect(rows([check(1, 0, .exact, minute: 2), check(2, 0, .exact, minute: 2)]) == 2)
        // A clock that was wrong.
        #expect(rows([check(1, 0, .exact, minute: 20), check(2, 0, .exact, minute: 3)]) == 2)
        // Without a number only where there is no other.
        #expect(rows([check(1, 0, .sample, minute: 1), check(2, nil, .notCounted, minute: 2)]) == 1)
        #expect(rows([check(2, nil, .notCounted, minute: 2)]) == 2)
    }

    /// The clock was wrong then, for the first row as for the last.
    @Test func aTimeThatLiesAheadIsNotGiven() {
        let start = Date(timeIntervalSince1970: 60), end = Date(timeIntervalSince1970: 120)
        let evidence = Evidence(count: .exact, source: .query, readAt: end, readFrom: start, rowsRead: 9)
        #expect(evidence.timed(by: end) == evidence)
        let unknown = evidence.timed(by: Date(timeIntervalSince1970: 90))
        #expect(unknown == Evidence(count: .exact, source: .query, rowsRead: 9))
    }

    @Test func aTableThatChangedIsSaid() throws {
        func change(from before: SchemaSnapshot = Self.shop(), _ now: SchemaSnapshot) throws -> RelationshipCheck.Change? {
            let measurements = self.measurements(try makeStore())
            try keep(withoutParent: 3, minute: 1, of: before, in: measurements)
            let found = try #require(try measurements.relationships(in: now).first), check = try #require(found.checks.first)
            #expect(check.withoutParent == 3)
            return found.marks?.change(since: check.marks)
        }
        #expect(try change(Self.shop()) == nil)
        #expect(try change(Self.shop(column: "bigint")) == .table)
        #expect(try change(Self.shop(more: [Compared.column("note", "text")])) == .table)
        #expect(try change(Self.shop(key: "bigint")) == .target)
        #expect(try change(Self.shop(column: "bigint", key: "bigint")) == .table)
        // A key that is declared since does not change what was counted.
        #expect(try change(Self.shop(foreignKeys: [Self.foreignKey()])) == nil)
        // Nobody can tell where a length was not read.
        let cut = Self.shop(column: "numeric", unknown: ["type_length"])
        #expect(try change(from: cut, Self.shop(column: "numeric(9,0)")) == nil)
    }

    /// The numbers were right for the tables of then, which the change says.
    @Test func aRelationshipOfAMissingTableIsLeftOut() throws {
        let measurements = self.measurements(try makeStore())
        try keep(withoutParent: 3, minute: 1, in: measurements)
        let customers = Compared.table("customers", [Compared.column("id", key: true)])
        #expect(try measurements.relationships(in: Compared.snapshot(.postgres, [customers])).isEmpty)

        func change(key: Bool, column: String) throws -> RelationshipCheck.Change? {
            let tables = [
                Compared.table("customers", [Compared.column("id", key: key)]),
                Compared.table("orders", [Compared.column("id", key: true), Compared.column(column, nullable: true)]),
            ]
            let found = try #require(try measurements.relationships(in: Compared.snapshot(.postgres, tables)).first)
            let check = try #require(found.checks.first)
            #expect(check.rows == 100 && check.withoutParent == 3 && check.empty == 10)
            return found.marks?.change(since: check.marks)
        }
        #expect(try change(key: true, column: "customer_id") == nil)
        #expect(try change(key: true, column: "customer") == .table)
        #expect(try change(key: false, column: "customer_id") == .target)
    }

    @Test func anotherServerHasItsOwn() throws {
        let store = try makeStore(), here = self.measurements(store), there = self.measurements(store, on: "test.example.com")
        try keep(withoutParent: 3, minute: 1, in: here)
        #expect(try there.relationships(in: Self.shop()).isEmpty)
        try keep(withoutParent: 0, minute: 2, in: there)
        #expect(try here.relationships(in: Self.shop()).flatMap(\.checks).map(\.withoutParent) == [3])
        #expect(try there.relationships(in: Self.shop()).flatMap(\.checks).map(\.withoutParent) == [0])
    }

    /// A finding about a foreign key that is off names the key, which can be
    /// made again with another target.
    @Test func aKeyHasTheNumbersOfItsTarget() throws {
        let schema = Self.shop(foreignKeys: [Self.foreignKey()]), measurements = self.measurements(try makeStore())
        try keep(withoutParent: 3, minute: 1, of: schema, in: measurements)
        let place = SchemaAnnotation.Place.constraint("orders_customer", columns: ["customer_id"], of: Self.subject().table)
        func rows(in schema: SchemaSnapshot) throws -> RelationshipRows { try #require(RelationshipRows(ofKeyAt: place, in: schema)) }
        let found = try #require(try measurements.relationships(in: schema).first), asked = try rows(in: schema)
        #expect(asked.subject == found.subject && asked.marks == found.marks && asked.marks != nil)

        let other = Self.shop(foreignKeys: [Self.foreignKey(to: "clients")])
        #expect(try measurements.relationships(in: other).map(\.subject) == [Self.subject()])
        #expect(try rows(in: other).subject == Self.subject("clients"))
        // It can no longer be read, and what was counted is still of it.
        let without = Compared.snapshot(.postgres, schema.objects.filter { $0.key.name == "orders" })
        let lost = try rows(in: without)
        #expect(lost.reading == nil && lost.subject == Self.subject())
    }
}
