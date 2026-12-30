import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Relationships whose rows are to check")
struct RowsToCheckOrderTests {
    private typealias Numbers = [TableRef: [Measurements.Kept]]

    /// With a foreign key over `customer_id`.
    private static func table(
        _ name: String, enforced: Bool? = false, validated: Bool? = false, to target: String = "customers", more: [Compared.Column] = []
    ) -> SchemaSnapshot.Object {
        var key = Compared.key(name + "_customer_fkey", to: target)
        (key.isEnforced, key.isValidated) = (enforced, validated)
        return Compared.table(
            name, [Compared.column("id", key: true), Compared.column("customer_id", nullable: true)] + more, rules: TableRules(foreignKeys: [key])
        )
    }

    private static func shop(_ tables: [SchemaSnapshot.Object], on engine: SchemaSnapshot.Engine = .postgres) -> SchemaSnapshot {
        Compared.snapshot(engine, [Compared.table("customers", [Compared.column("id", key: true)])] + tables)
    }

    private static func statistics(_ rows: [String: Int64]) -> StatsReading {
        StatsReading(rows: rows.sorted { $0.key < $1.key }.map { name, count in
            SchemaStatsRecord(profileID: UUID(), database: "public", name: name, rows: count, updatedAt: Annotated.now)
        })
    }

    /// Every row of these tables has a customer.
    private static func counted(_ names: [String], in schema: SchemaSnapshot) throws -> Numbers {
        try names.reduce(into: [:]) { all, name in
            let subject = RelationshipSubject(
                table: Annotated.place(name).object, columns: ["customer_id"],
                target: RelationshipTarget(table: TableRef(database: "public", name: "customers"), columns: ["id"])
            )
            let rows = RelationshipRows(subject, in: schema), key = try #require(rows.parentKey)
            let evidence = Evidence(count: .exact, source: .query, readAt: Annotated.now, rowsRead: 100)
            let number = ReadingResult.Number(measure: .withoutParent(key), value: 0, evidence: evidence)
            all[TableRef(database: "public", name: name)] = [Measurements.Kept(number: number, tableMark: rows.marks?.text)]
        }
    }

    private static func confirmed(_ table: String, to target: String = "customers") -> SchemaAnnotation {
        Annotated.entry("public.\(target) (id)", at: Annotated.place(table, "customer_id"), field: .refersTo)
    }

    private static func names(_ rows: RowsToCheck) -> [String] { rows.items.map(\.subject.table.name) }

    /// Nor is a key whose other table is not in the schema that was read.
    @Test func whatTheServerKeepsIsNotListed() throws {
        let plain = Compared.table("notes", [Compared.column("id", key: true), Compared.column("customer_id", nullable: true)])
        let schema = Self.shop([
            Self.table("a_kept", enforced: true, validated: true), Self.table("b_unsaid", enforced: true, validated: nil),
            Self.table("c_unchecked", enforced: true, validated: false), Self.table("d_off", enforced: false, validated: true),
            Self.table("e_depends", enforced: nil, validated: nil), Self.table("f_lost", to: "gone"), plain,
        ])
        let checked = try CheckedSchema.once(schema, StatsReading(), measurements: [:], dialect: nil), rows = checked.report(answers: []).rowsToCheck
        // Rows without a match are rare where the server keeps the key.
        #expect(Self.names(rows) == ["c_unchecked", "d_off", "e_depends", "b_unsaid"] && rows.neverCounted == 4)
        #expect(rows.items.first?.key == Annotated.constraint("c_unchecked_customer_fkey", of: "c_unchecked"))
        #expect(rows.items.map(\.declaration) == [.notChecked, .notEnforced, .declared, .declared])

        // What a person confirmed, each once, and with no foreign key.
        let decided = checked.report(answers: [Self.confirmed("notes"), Self.confirmed("d_off")]).rowsToCheck
        #expect(Self.names(decided) == ["c_unchecked", "d_off", "e_depends", "notes", "b_unsaid"] && decided.neverCounted == 5)
        #expect(decided.items.filter { $0.key == nil }.map(\.subject.table.name) == ["notes"])
        #expect(decided.items.first { $0.key == nil }?.declaration == .notDeclared)
        #expect(checked.report(answers: []).rowsToCheck.items == rows.items)
    }

    /// No reading can compare them.
    @Test func whatRefersToAViewIsNotListed() throws {
        let plain = Compared.table("notes", [Compared.column("id", key: true), Compared.column("customer_id", nullable: true)])
        let schema = Self.shop([plain, Compared.view("clients", "SELECT id FROM customers")])
        let checked = try CheckedSchema.once(schema, StatsReading(), measurements: [:], dialect: nil)
        let report = checked.report(answers: [Self.confirmed("notes", to: "clients")])
        #expect(report.relationships?.standing.count == 1 && report.rowsToCheck.items.isEmpty)
    }

    /// A small table is read at once, and nobody knows how small one without an
    /// estimate is.
    @Test func whatWasNeverCountedComesFirst() throws {
        let schema = Self.shop(["counted", "large", "small", "unknown"].map { Self.table($0) } + [Self.table("a_kept", enforced: true, validated: nil)])
        let statistics = Self.statistics(["counted": 1, "large": 5_000, "small": 20, "a_kept": 1])
        func check(_ numbers: Numbers) throws -> CheckedSchema { try CheckedSchema.once(schema, statistics, measurements: numbers, dialect: nil) }
        let checked = try check(Self.counted(["counted"], in: schema)), first = checked.report(answers: []).rowsToCheck
        #expect(Self.names(first) == ["small", "large", "unknown", "counted", "a_kept"] && first.neverCounted == 4)
        #expect(first.items.map(\.tableRows) == [20, 5_000, nil, 1, 1])

        // A count leaves the row where the person is, until the checks are
        // made anew.
        let more = try Self.counted(["counted", "small"], in: schema)
        let then = try checked.withMeasurements(more).report(answers: []).rowsToCheck
        #expect(then.items == first.items && then.neverCounted == 3)
        #expect(try Self.names(check(more).report(answers: []).rowsToCheck) == ["large", "unknown", "counted", "small", "a_kept"])
    }

    /// Of a count from before a table changed a new one says more than of one
    /// that is right.
    @Test func whatWasCountedBeforeAChangeComesBetween() throws {
        let names = ["changed", "counted", "never"], schema = Self.shop(names.map { Self.table($0) })
        let now = Self.shop([Self.table("changed", more: [Compared.column("note", "text")])] + names.dropFirst().map { Self.table($0) })
        let numbers = try Self.counted(["changed", "counted"], in: schema)
        let checked = try CheckedSchema.once(now, StatsReading(), measurements: numbers, dialect: nil)
        let first = checked.report(answers: []).rowsToCheck
        #expect(Self.names(first) == ["never", "changed", "counted"] && first.neverCounted == 1)

        // Counted again, it stays until the checks are made anew.
        let again = try Self.counted(["changed", "counted"], in: now)
        #expect(try Self.names(checked.withMeasurements(again).report(answers: []).rowsToCheck) == ["never", "changed", "counted"])
        let statistics = Self.statistics(["changed": 9, "counted": 5])
        let anew = try CheckedSchema.once(now, statistics, measurements: again, dialect: nil).report(answers: []).rowsToCheck
        #expect(Self.names(anew) == ["never", "counted", "changed"])
    }

    @Test func numbersThatCannotBeReadListNothing() throws {
        let schema = Self.shop([Self.table("orders")])
        #expect(try CheckedSchema.once(schema, StatsReading(), dialect: nil).report(answers: []).rowsToCheck.items.isEmpty)
        #expect(try CheckedSchema.once(schema, StatsReading(), measurements: [:], dialect: nil).report(answers: []).rowsToCheck.items.count == 1)
    }

    /// The names of all tables are looked at once, and not for each key: that
    /// would be 400 million here.
    @Test(.timeLimit(.minutes(1))) func aLargeSchemaIsListedAtOnce() throws {
        let names = (0..<20_000).map { "t\($0)" }
        let schema = Self.shop(names.map { Self.table($0, enforced: true, validated: nil) }, on: .mysql)
        let rows = Dictionary(uniqueKeysWithValues: names.enumerated().map { (ObjectKey(database: "public", name: $1), Int64(20_000 - $0)) })
        let checks = try RowChecks(schema, [:], tableRows: rows), counted = try Self.counted(["t0"], in: schema)
        let decisions = RelationshipDecisions([], engine: .mysql, collation: nil), decided = DecidedRelationships(decisions, in: schema)
        let later = try RowChecks(schema, counted, after: checks)
        for one in [checks, later] {
            let list = one.run(decided, in: schema).toCheck
            #expect(list.items.count == 20_000 && list.items.first?.subject.table.name == "t19999")
        }
    }

    /// The same of what a person confirmed, with each answer.
    @Test(.timeLimit(.minutes(1))) func manyConfirmedRelationshipsAreListedAtOnce() throws {
        let columns = [Compared.column("id", key: true), Compared.column("customer_id", nullable: true)]
        let names = (0..<20_000).map { "t\($0)" }, schema = Self.shop(names.map { Compared.table($0, columns) })
        let decided = DecidedRelationships(RelationshipDecisions(names.map { Self.confirmed($0) }, engine: .postgres, collation: nil), in: schema)
        #expect(try RowChecks(schema, [:]).run(decided, in: schema).toCheck.items.count == 20_000)
    }
}
