import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Testing

/// The body of an `@inlinable` function takes nothing that is less than
/// public, so this compiles only while each part that it uses is public.
@inlinable
public func names(among entries: [SchemaAnnotation]) -> [String] {
    entries.filter(\.field.isNameOrDescription).map(\.value)
}

@inlinable
public func withoutTurns(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.filter { !AnnotationText.turnsText($0) }))
}

@inlinable
public func isOneTable(_ one: TableRef, _ other: TableRef, in snapshot: SchemaSnapshot) -> Bool {
    let rule = NameRule(snapshot)
    func key(_ table: TableRef) -> String { rule.folded([.object(table.database), .object(table.name), .word("table")]) }
    return key(one) == key(other)
}

@inlinable
public func isOneColumn(_ one: String, _ other: String, in snapshot: SchemaSnapshot) -> Bool {
    let rule = NameRule(snapshot)
    return rule.folded(.column(one)) == rule.folded(.column(other))
}

@inlinable
public func renaming(_ old: String, to new: String, at place: SchemaAnnotation.Place, in snapshot: SchemaSnapshot) -> SchemaAnnotation.Place? {
    place.renamingColumns { isOneColumn($0, old, in: snapshot) ? new : nil }
}

@Suite("Texts about a schema from public parts")
struct AnnotationModuleTests {
    @Test func aFieldThatIsNotKnownIsNoName() {
        let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "orders", kind: "table"), column: "state")
        let fields: [SchemaAnnotation.Field] = [.displayName, .description, .refersTo, .init(rawValue: "of_a_later_version")]
        let entries = fields.map { field in
            SchemaAnnotation(
                place: place, field: field, value: field.rawValue, state: .confirmed, source: .person, author: nil,
                changedAt: Date(timeIntervalSince1970: 0)
            )
        }
        #expect(names(among: entries) == [SchemaAnnotation.Field.displayName, .description].map(\.rawValue))
    }

    private func snapshot(_ engine: SchemaSnapshot.Engine, collation: String? = nil) -> SchemaSnapshot {
        SchemaSnapshot(
            engine: engine, version: "", readAt: Date(timeIntervalSince1970: 0), schemas: [], objects: [],
            facts: CatalogFacts(database: nil, collation: collation, seesEverything: true)
        )
    }

    @Test func namesAreComparedByTheirCharacters() {
        // The same word for `String`, and two names for a server.
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        for engine in SchemaSnapshot.Engine.allCases {
            let snapshot = self.snapshot(engine)
            #expect(!isOneTable(TableRef(name: composed), TableRef(name: decomposed), in: snapshot), "\(engine)")
            #expect(!isOneColumn(composed, decomposed, in: snapshot), "\(engine)")
            #expect(isOneColumn(composed, composed, in: snapshot), "\(engine)")
            // A schema and a table do not run into each other.
            #expect(!isOneTable(TableRef(database: "a", name: "bc"), TableRef(database: "ab", name: "c"), in: snapshot), "\(engine)")
        }
    }

    @Test func theCaseOfANameCountsAsTheEngineSays() {
        let one = TableRef(database: "shop", name: "Orders"), other = TableRef(database: "Shop", name: "orders")
        let rules: [(snapshot: SchemaSnapshot, tables: Bool, columns: Bool)] = [
            (snapshot(.postgres), false, false), (snapshot(.mysql), false, true), (snapshot(.mariadb), false, true),
            (snapshot(.sqlite), true, true), (snapshot(.sqlserver, collation: "Latin1_General_CI_AS"), true, true),
            (snapshot(.sqlserver, collation: "Latin1_General_CS_AS"), false, false), (snapshot(.sqlserver), false, false),
        ]
        for rule in rules {
            #expect(isOneTable(one, other, in: rule.snapshot) == rule.tables, "\(rule.snapshot.engine)")
            #expect(isOneColumn("ID", "id", in: rule.snapshot) == rule.columns, "\(rule.snapshot.engine)")
        }
    }

    @Test func aConstraintWithoutANameFollowsItsColumns() {
        func place(_ kind: String, _ column: String?) -> SchemaAnnotation.Place {
            SchemaAnnotation.Place(object: SchemaObjectKey(database: "shop", name: "lines", kind: kind), column: column)
        }
        let unnamed = place("constraint", "(order_id, place)")
        #expect(renaming("place", to: "position", at: unnamed, in: snapshot(.postgres)) == place("constraint", "(order_id, position)"))
        #expect(renaming("PLACE", to: "position", at: unnamed, in: snapshot(.mysql)) == place("constraint", "(order_id, position)"))
        #expect(renaming("PLACE", to: "position", at: unnamed, in: snapshot(.postgres)) == nil)
        // One with a name keeps it, and a column is no constraint.
        #expect(renaming("place", to: "position", at: place("constraint", "place"), in: snapshot(.postgres)) == nil)
        #expect(renaming("place", to: "position", at: place("table", "place"), in: snapshot(.postgres)) == nil)
    }

    /// The store leaves out what is said to turn a text, and nothing beside it.
    @Test func aTextIsKeptWithoutWhatTurnsIt() throws {
        let store = try BerryStore(path: ":memory:"), profile = ConnectionProfile(driverID: "sqlite", name: "Shop")
        try store.save(profile)
        let annotations = SchemaAnnotations(store: store, profileID: profile.id, catalog: nil, engine: .sqlite)
        let around = String(String.UnicodeScalarView((UInt32(0x2010)...0x2070).compactMap { Unicode.Scalar($0) }))
        let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "orders", kind: "table"))
        let edit = SchemaAnnotations.Edit(place: place, field: .description, value: "a\(around)b", former: nil)
        #expect(try annotations.confirm([edit], by: nil, seen: [:], at: Date()).isEmpty)
        let kept = try #require(try annotations.all().first?.value)
        #expect(Array(kept.unicodeScalars) == Array("a\(withoutTurns(around))b".unicodeScalars))
        #expect(around.unicodeScalars.count - withoutTurns(around).unicodeScalars.count == 9)
    }
}
