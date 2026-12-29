import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Taking names and descriptions over from a file")
struct AnnotationMergeTests {
    private enum Outcome: Equatable { case added, updated, unchanged, conflict }

    private func outcome(_ merge: AnnotationMerge) throws -> Outcome {
        let outcomes = Array(repeating: Outcome.added, count: merge.added.count) + Array(repeating: .updated, count: merge.updated.count)
            + Array(repeating: .unchanged, count: merge.unchanged) + Array(repeating: .conflict, count: merge.conflicts.count)
        #expect(outcomes.count == 1)
        return try #require(outcomes.first)
    }

    /// Merges one entry over another, and returns what is saved then.
    private func merge(_ mine: SchemaAnnotation?, _ theirs: SchemaAnnotation) throws -> (outcome: Outcome, saved: SchemaAnnotation?) {
        let shop = try Annotated(.postgres, mine.map { [$0] } ?? [])
        let merge = try shop.annotations.merge(Annotated.file([theirs]))
        #expect(try shop.annotations.apply(merge) == merge.saves)
        let all = try shop.annotations.all()
        #expect(all.count == 1)
        return (try outcome(merge), all.first)
    }

    @Test func aTextWithoutOneHereIsAdded() throws {
        for state in ["suggested", "confirmed", "rejected"] {
            let theirs = Annotated.entry("Orders", state: .init(rawValue: state))
            let result = try merge(nil, theirs)
            #expect(result.outcome == .added && result.saved == theirs)
        }
    }

    @Test func ofOneValueTheStrongerAndThenTheLaterStays() throws {
        let confirmed = Annotated.entry("Orders"), suggested = Annotated.entry("Orders", state: .suggested, author: nil, date: Annotated.later)
        let later = Annotated.entry("Orders", author: "Binh", date: Annotated.later)
        #expect(try merge(suggested, confirmed) == (.updated, confirmed))
        #expect(try merge(confirmed, suggested) == (.unchanged, confirmed))
        #expect(try merge(confirmed, later) == (.updated, later))
        #expect(try merge(later, confirmed) == (.unchanged, later))
        #expect(try merge(confirmed, confirmed) == (.unchanged, confirmed))
    }

    @Test func aConfirmedTextWinsOverASuggestedOne() throws {
        let confirmed = Annotated.entry("Orders"), suggested = Annotated.entry("Sales", state: .suggested, date: Annotated.later)
        #expect(try merge(suggested, confirmed) == (.updated, confirmed))
        #expect(try merge(confirmed, suggested) == (.unchanged, confirmed))
    }

    @Test func ofTwoSuggestionsTheLaterStays() throws {
        let early = Annotated.entry("Orders", state: .suggested), late = Annotated.entry("Sales", state: .suggested, date: Annotated.later)
        #expect(try merge(early, late) == (.updated, late))
        #expect(try merge(late, early) == (.unchanged, late))
    }

    /// Whichever is later, and mine until a person decides.
    @Test func twoConfirmedTextsAreAConflict() throws {
        for date in [Annotated.now.addingTimeInterval(-60), Annotated.later] {
            let mine = Annotated.entry("Orders"), theirs = Annotated.entry("Sales", author: "Binh", date: date)
            #expect(try merge(mine, theirs) == (.conflict, mine))

            let shop = try Annotated(.postgres, [mine])
            var found = try shop.annotations.merge(Annotated.file([theirs]))
            #expect(found.conflicts.map(\.mine) == [mine] && found.conflicts.map(\.theirs) == [theirs] && found.saves == 0)
            for place in found.conflicts.indices { found.conflicts[place].takesTheirs = true }
            #expect(found.saves == 1)
            #expect(try shop.annotations.apply(found) == 1)
            #expect(try shop.annotations.all() == [theirs])
        }
    }

    @Test func dismissedAndConfirmedAreAConflict() throws {
        func answer(_ value: String, _ state: SchemaAnnotation.State, date: Date = Annotated.now) -> SchemaAnnotation {
            Annotated.entry(value, field: .finding(.noPrimaryKey), state: state, date: date)
        }
        let answered = answer("A log", .confirmed), dismissed = answer("A log", .dismissed, date: Annotated.later)
        #expect(try merge(answered, dismissed) == (.conflict, answered))
        #expect(try merge(dismissed, answered) == (.conflict, dismissed))
        #expect(try merge(dismissed, answer("Dropped soon", .dismissed)) == (.conflict, dismissed))

        // Among those of one state the later stays, and none gives way to a
        // suggestion.
        #expect(try merge(answer("A log", .dismissed), dismissed) == (.updated, dismissed))
        #expect(try merge(dismissed, answer("Other", .suggested, date: Annotated.later)) == (.unchanged, dismissed))
        #expect(try merge(answer("Other", .suggested, date: Annotated.later), dismissed) == (.updated, dismissed))
    }

    @Test func aStateOfALaterVersionReplacesNothing() throws {
        let rejected = Annotated.entry("Sales", state: .init(rawValue: "rejected"), date: Annotated.later)
        for mine in [Annotated.entry("Orders"), Annotated.entry("Orders", state: .suggested)] {
            #expect(try merge(mine, rejected) == (.unchanged, mine))
            let late = Annotated.entry("Orders", date: Annotated.later.addingTimeInterval(60))
            #expect(try merge(rejected, late) == (.unchanged, rejected))
        }
    }

    /// Whichever side stays, it gets the keys of the other.
    @Test func unknownKeysAreMergedForOneValueOnly() throws {
        let mine = Annotated.entry("Orders", more: #"{"rank":1,"reviewed_by":"Binh"}"#)
        let both = #"{"rank":1,"reviewed_by":"Binh","team":"sales"}"#
        let earlier = Annotated.entry("Orders", date: Annotated.now.addingTimeInterval(-60), more: #"{"rank":2,"seen":{"unit":"cent"},"team":"sales"}"#)
        #expect(try merge(mine, earlier) == (.updated, Annotated.entry("Orders", more: both)))
        #expect(try merge(Annotated.entry("Orders", more: both), earlier).outcome == .unchanged)
        let later = Annotated.entry("Orders", date: Annotated.later, more: #"{"team":"sales"}"#)
        #expect(try merge(mine, later) == (.updated, Annotated.entry("Orders", date: Annotated.later, more: both)))

        let suggested = Annotated.entry("Sales", state: .suggested, more: #"{"team":"sales"}"#)
        #expect(try merge(suggested, mine) == (.updated, mine))
        #expect(try merge(mine, suggested) == (.unchanged, mine))
    }

    // MARK: Saving

    @Test func nothingIsWrittenBeforeApply() throws {
        let mine = Annotated.entry("Orders", state: .suggested)
        let shop = try Annotated(.postgres, [mine])
        let merge = try shop.annotations.merge(Annotated.file([
            Annotated.entry("Sales"), Annotated.entry("Bills", at: Annotated.place("invoices")),
        ]))
        #expect(merge.saves == 2)
        #expect(try shop.annotations.all() == [mine])
    }

    @Test func entryChangedInAnotherWindowIsAConflict() throws {
        let shop = try Annotated(.postgres, [Annotated.entry("Orders", state: .suggested), Annotated.entry("Bill", at: Annotated.place("bills"))])
        let file = Annotated.file([
            Annotated.entry("Sales"), Annotated.entry("Bills", at: Annotated.place("invoices")), Annotated.entry("Bills", at: Annotated.place("bills")),
            Annotated.entry("Buyers", at: Annotated.place("customers")),
        ])
        var merge = try shop.annotations.merge(file)
        for place in merge.conflicts.indices { merge.conflicts[place].takesTheirs = true }
        #expect(merge.saves == 4 && merge.conflicts.count == 1)

        // Another window confirms one, adds one and changes the third.
        let edits = [("orders", "Purchases", "Orders"), ("invoices", "Invoices", nil), ("bills", "Receipts", "Bill")] as [(String, String, String?)]
        for (table, name, former) in edits {
            try shop.confirm(name, over: former, at: Annotated.place(table))
        }
        #expect(try shop.annotations.apply(merge) == 1)
        #expect(try Set(shop.values()) == ["Purchases", "Invoices", "Receipts", "Buyers"])
        let again = try shop.annotations.merge(file)
        #expect(again.conflicts.count == 3 && again.unchanged == 1 && again.saves == 0)
    }

    /// An entry that was deleted in the meantime does not come back.
    @Test func entryDeletedInAnotherWindowStaysAway() throws {
        let shop = try Annotated(.postgres, [Annotated.entry("Orders", state: .suggested)])
        let merge = try shop.annotations.merge(Annotated.file([Annotated.entry("Sales")]))
        try shop.confirm("", over: "Orders")
        #expect(try shop.annotations.apply(merge) == 0)
        #expect(try shop.values().isEmpty)
    }

    /// The entry that is replaced keeps its place in the store.
    @Test func aReplacedEntryKeepsItsID() throws {
        let shop = try Annotated(.postgres, [Annotated.entry("Orders", state: .suggested)])
        func id() throws -> Int64? { try shop.store.schemaAnnotations(profileID: shop.profile, catalog: nil).first?.id }
        let before = try id()
        #expect(try shop.annotations.apply(shop.annotations.merge(Annotated.file([Annotated.entry("Sales")]))) == 1)
        #expect(try before != nil && id() == before && shop.values() == ["Sales"])
    }

    // MARK: Places

    @Test func oneSchemaOnEachSideIsMapped() throws {
        let shop = try Annotated()
        let file = Annotated.file([Annotated.entry("Orders", at: Annotated.place(in: "dev")), Annotated.entry("Bills", at: Annotated.place("gone", in: "dev"))])
        let now = Compared.snapshot(.postgres, [Compared.table("orders", [Compared.column("id")])])
        let merge = try shop.annotations.merge(file, in: now)
        #expect(merge.schemas == ["dev": "public"])
        #expect(merge.added.map(\.place) == [Annotated.place(), Annotated.place("gone")] && merge.withoutObject == 1)
        #expect(merge.addedWithoutObject == 1)
        // The one that is here already is not among the new ones.
        let filled = try Annotated()
        #expect(try filled.annotations.apply(filled.annotations.merge(file, in: now)) == 2)
        let again = try filled.annotations.merge(file, in: now)
        #expect(again.withoutObject == 1 && again.addedWithoutObject == 0)

        // Nothing is guessed with two on a side, or without a schema.
        let two = Compared.snapshot(.postgres, [Compared.table("orders", []), Compared.table("orders", in: "archive", [])])
        #expect(try shop.annotations.merge(file, in: two).schemas.isEmpty)
        let unknown = try shop.annotations.merge(file)
        #expect(unknown.schemas.isEmpty && unknown.withoutObject == nil)
        #expect(try shop.annotations.merge(file, schemas: ["dev": "archive"], in: now).added.first?.place.object.database == "archive")
    }

    /// The query of a view and the name of a type can hold the schema.
    @Test func whatNamesTheOldSchemaIsNotComparedAfterTheMapping() throws {
        let view = Annotated.place("big", in: "dev", kind: "view")
        let written = Compared.view("big", in: "dev", "SELECT id FROM dev.orders", release: "17")
        let entries = [
            Annotated.entry("Large", at: view, seen: AnnotationFacts(written, column: nil, on: .postgres)),
            Annotated.entry("State", at: Annotated.place("orders", "state", in: "dev"), seen: AnnotationFacts(type: #""dev".status"#, comment: "af63dc4c8601ec8c")),
            Annotated.entry("Total", at: Annotated.place("orders", "total", in: "dev"), seen: AnnotationFacts(type: "integer")),
        ]
        let shop = try Annotated()
        let mapped = try shop.annotations.merge(Annotated.file(entries), schemas: ["dev": "public"]).added
        #expect(mapped.map(\.seen) == [nil, AnnotationFacts(comment: "af63dc4c8601ec8c"), AnnotationFacts(type: "integer")])
        #expect(try shop.annotations.merge(Annotated.file(entries)).added.map(\.seen) == entries.map(\.seen))
    }

    @Test func anAnswerKeepsItsKindAndIsNotComparedInAnotherSchema() throws {
        let seen = AnnotationFacts(evidence: "cbf29ce484222325")
        let theirs = Annotated.answer("For the audit", to: .indexIdle, at: Annotated.index("ORDERS_NOTE", of: "Orders", in: "dev"), seen: seen)
        let gone = Annotated.answer("Dropped", to: .indexIdle, at: Annotated.index("gone", of: "Orders", in: "dev"))
        let rules = TableRules(indexes: [TableRules.Index(name: "orders_note", method: nil, isUnique: false)])
        let now = Compared.snapshot(.mysql, [Compared.table("orders", in: "prod", [Compared.column("note")], rules: rules)])
        let merge = try Annotated(.mysql).annotations.merge(Annotated.file([theirs, gone], engine: .mysql), in: now)
        #expect(merge.schemas == ["dev": "prod"])
        #expect(merge.added.map(\.place) == [
            // Also what is gone is found by the name that its table has here.
            Annotated.index("orders_note", in: "prod"), Annotated.index("gone", in: "prod"),
        ])
        #expect(merge.added.map(\.seen) == [nil, nil])
        // It is not among the entries that can be given another table.
        #expect(merge.withoutObject == 0)
    }

    @Test func onlyTheTextsWithoutAPlaceAreCounted() throws {
        let gone = Annotated.place("orders", "legacy_code")
        let file = Annotated.file([
            Annotated.entry("Code of the old shop", at: gone, field: .description), Annotated.answer("An import", to: .keyTypeDiffers, at: gone),
        ])
        let now = Compared.snapshot(.postgres, [Compared.table("orders", [Compared.column("id")])])
        let merge = try Annotated().annotations.merge(file, in: now)
        #expect(merge.added.count == 2 && merge.withoutObject == 1 && merge.addedWithoutObject == 1)
    }

    @Test func twoSchemasThatBecomeOneDoNotOverwriteEachOther() throws {
        let shop = try Annotated()
        let file = Annotated.file([Annotated.entry("Orders", at: Annotated.place(in: "a")), Annotated.entry("Sales", at: Annotated.place(in: "b"))])
        let merge = try shop.annotations.merge(file, schemas: ["a": "public", "b": "public"])
        #expect(merge.added.isEmpty && merge.leftOut.names == ["public.orders: display_name"])
    }

    @Test func aNameIsTakenAsTheServerSpellsIt() throws {
        let shop = try Annotated(.mysql)
        let now = Compared.snapshot(.mysql, [Compared.table("orders", in: "shop", [Compared.column("customer")])])
        let file = Annotated.file([Annotated.entry("Buyer", at: Annotated.place("Orders", "Customer", in: "shop"))], engine: .mysql)
        let merge = try shop.annotations.merge(file, in: now)
        #expect(merge.added.map(\.place) == [Annotated.place("orders", "customer", in: "shop")] && merge.withoutObject == 0)
    }

    @Test func twoSpellingsOfOnePlaceAreBothLeftOut() throws {
        let file = Annotated.file([
            Annotated.entry("Buyer", at: Annotated.place("orders", "Customer")), Annotated.entry("Client", at: Annotated.place("orders", "customer")),
        ], engine: .sqlite)
        let merge = try Annotated(.sqlite).annotations.merge(file)
        #expect(merge.added.isEmpty && merge.leftOut.count == 2)
        #expect(try Annotated(.postgres).annotations.merge(file).added.count == 2)
    }

    /// Both are tables of a MySQL server on Linux, and one of them is new here.
    @Test func twoTablesThatDifferInCaseStayTwo() throws {
        let shop = try Annotated(.mysql, [Annotated.entry("Orders", at: Annotated.place("orders", in: "shop"))])
        let merge = try shop.annotations.merge(Annotated.file([
            Annotated.entry("Old orders", at: Annotated.place("Orders", in: "shop")), Annotated.entry("Orders", at: Annotated.place("orders", in: "shop")),
        ], engine: .mysql))
        #expect(merge.added.map(\.value) == ["Old orders"] && merge.unchanged == 1)
        #expect(try shop.annotations.apply(merge) == 1)
        #expect(try Set(shop.values()) == ["Old orders", "Orders"])
    }

    /// A type has another name there, which would look like a change.
    @Test func whatAnotherEngineSawIsNotCompared() throws {
        let entry = Annotated.entry("Total", seen: AnnotationFacts(type: "int4"), more: #"{"rank":1,"seen":{"unit":"cent"}}"#)
        let merge = try Annotated(.sqlserver).annotations.merge(Annotated.file([entry], engine: .postgres))
        #expect(merge.added.first?.seen == nil && merge.added.first?.more == #"{"rank":1}"#)
    }

    /// As when a connection was changed to a database with another name.
    @Test func namesOfAnotherDatabaseAreTakenOver() throws {
        let shop = try Annotated(.postgres, catalog: "shop_old", [Annotated.entry("Orders"), Annotated.entry("Bills", at: Annotated.place("invoices"))])
        let now = shop.opened("shop")
        #expect(try now.apply(now.merge(Annotated.file(shop.annotations.all()))) == 2)
        #expect(try now.all() == shop.annotations.all())
        #expect(try shop.store.annotatedCatalogs(profileID: shop.profile).map { $0.count } == [2, 2])
    }

    // MARK: Relationships

    private static let column = Annotated.place("orders", "customer_id")

    private static func rejected(_ value: String, date: Date = Annotated.now, author: String = "An", more: String? = nil) -> SchemaAnnotation {
        Annotated.entry(value, at: column, field: .refersNotTo, state: .dismissed, author: author, date: date, more: more)
    }

    @Test func rejectionsOfTwoFilesAreJoined() throws {
        let mine = Self.rejected("crm.a (id)\ncrm.c (id)", more: #"{"rank":1}"#)
        let theirs = Self.rejected("crm.b (id)\ncrm.c (id)", date: Annotated.later, author: "Binh")
        for (one, other) in [(mine, theirs), (theirs, mine)] {
            let result = try merge(one, other)
            #expect(result.outcome == .updated)
            #expect(result.saved == Self.rejected("crm.a (id)\ncrm.b (id)\ncrm.c (id)", date: Annotated.later, author: "Binh"))
        }
        // Of two lists of which one has the other in it, that one stays.
        let more = Self.rejected("crm.a (id)\ncrm.b (id)\ncrm.c (id)", author: "Binh")
        let (longer, shorter) = (try merge(mine, more), try merge(more, mine))
        #expect(longer.outcome == .updated && longer.saved == more)
        #expect(shorter.outcome == .unchanged && shorter.saved == more)
    }

    /// What one of the two people decided is not in doubt.
    @Test func aTargetInDoubtIsDecidedByTheOtherFile() throws {
        let mine = Self.rejected("crm.a (id)?\ncrm.b (id)"), theirs = Self.rejected("crm.a (id)\ncrm.c (id)?", date: Annotated.later)
        for (one, other) in [(mine, theirs), (theirs, mine)] {
            #expect(try merge(one, other).saved?.value == "crm.a (id)\ncrm.b (id)\ncrm.c (id)?")
        }
    }

    /// The one in doubt is about the table that had the name before, and the
    /// other file says nothing about that one.
    @Test func aTargetInDoubtBesideADecidedOneStays() throws {
        let mine = Self.rejected("crm.a (id)\ncrm.a (id)?"), theirs = Self.rejected("crm.a (id)\ncrm.b (id)", date: Annotated.later)
        for (one, other) in [(mine, theirs), (theirs, mine)] {
            #expect(try merge(one, other).saved?.value == "crm.a (id)\ncrm.a (id)?\ncrm.b (id)")
        }
    }

    /// The list of one of them is in doubt as a whole, as after the name of the
    /// column was given to another one.
    @Test func aListInDoubtIsNotReplaced() throws {
        func doubted(_ value: String, date: Date = Annotated.now, source: SchemaAnnotation.Source = .person) -> SchemaAnnotation {
            Annotated.entry(value, at: Self.column, field: .refersNotTo, state: .suggested, source: source, author: "Binh", date: date)
        }
        let list = doubted("crm.a (id)\ncrm.b (id)", date: Annotated.later), decided = Self.rejected("crm.b (id)\ncrm.c (id)")
        for (mine, theirs) in [(list, decided), (decided, list)] {
            let result = try merge(mine, theirs)
            #expect(result.outcome == .updated && result.saved == Self.rejected("crm.a (id)?\ncrm.b (id)\ncrm.c (id)"))
        }
        // Nothing of the list is left to decide.
        let more = Self.rejected("crm.a (id)\ncrm.b (id)\ncrm.c (id)")
        #expect(try merge(list, more) == (.updated, more))
        #expect(try merge(more, list) == (.unchanged, more))

        // Both are in doubt, and stay so.
        let other = doubted("crm.b (id)\ncrm.c (id)")
        for (mine, theirs) in [(list, other), (other, list)] {
            let result = try merge(mine, theirs)
            #expect(result.outcome == .updated)
            #expect(result.saved == doubted("crm.a (id)\ncrm.b (id)\ncrm.c (id)", date: Annotated.later))
        }
        // What nobody said is not a list of a person.
        #expect(try merge(decided, doubted("crm.a (id)", source: .rule)) == (.unchanged, decided))
        #expect(try merge(doubted("crm.a (id)", source: .rule), decided) == (.updated, decided))
        // It does not replace a list in doubt either, whichever is later.
        for date in [Annotated.now, Annotated.later] {
            let rule = doubted("crm.d (id)", date: date, source: .rule)
            #expect(try merge(other, rule) == (.unchanged, other))
            #expect(try merge(rule, other) == (.updated, other))
        }
    }

    /// Nothing is cut off.
    @Test func rejectionsThatDoNotFitIntoOneAreAConflict() throws {
        func many(_ name: String) -> String { (100..<500).map { "crm.\(name)\($0) (id)" }.joined(separator: "\n") }
        let mine = Self.rejected(many("orders")), theirs = Self.rejected(many("people"))
        let result = try merge(mine, theirs)
        #expect(result.outcome == .conflict && result.saved == mine)
        var doubted = mine
        doubted.state = .suggested
        let another = try merge(doubted, theirs)
        #expect(another.outcome == .conflict && another.saved == doubted)
    }

    @Test func twoFilesThatDisagreeAreAConflict() throws {
        func confirmed(_ value: String) -> SchemaAnnotation { Annotated.entry(value, at: Self.column, field: .refersTo) }
        let mine = confirmed("crm.a (id)")
        let result = try merge(mine, confirmed("crm.b (id)"))
        #expect(result.outcome == .conflict && result.saved == mine)

        // One confirmed what the other ruled out. Both stay, and neither counts.
        let shop = try Annotated(.postgres, [mine])
        #expect(try shop.annotations.apply(shop.annotations.merge(Annotated.file([Self.rejected("crm.a (id)")]))) == 1)
        let decisions = RelationshipDecisions(try shop.annotations.all(), engine: .postgres, collation: nil)
        let target = try #require(RelationshipTarget("crm.a (id)")), orders = TableRef(database: "public", name: "orders")
        #expect(decisions.target(of: ["customer_id"], in: orders) == nil && !decisions.isRejected(target, for: ["customer_id"], in: orders))
        #expect(try shop.annotations.all().count == 2)
    }

    /// SQL Server takes both spellings for one here, and PostgreSQL does not.
    @Test func oneTargetInTwoSpellingsIsNoConflict() throws {
        func outcome(on engine: SchemaSnapshot.Engine, _ collation: String?) throws -> [Int] {
            let mine = Annotated.entry("crm.Customers (ID)", at: Self.column, field: .refersTo)
            let shop = try Annotated(engine, collation: collation, [mine])
            let theirs = Annotated.entry("crm.customers (id)", at: Self.column, field: .refersTo, date: Annotated.later)
            let merge = try shop.annotations.merge(Annotated.file([theirs], engine: engine))
            return [merge.updated.count, merge.conflicts.count]
        }
        #expect(try outcome(on: .sqlserver, "Latin1_General_CI_AS") == [1, 0])
        #expect(try outcome(on: .postgres, nil) == [0, 1])
    }

    /// The key has no name and no constraint in the schema, and its table has.
    @Test func aKeyOfSeveralColumnsGetsTheSpellingOfItsTable() throws {
        let now = Compared.snapshot(.mysql, [
            Compared.table("orders", in: "shop", [Compared.column("shop"), Compared.column("no")]),
            Compared.table("lines", in: "shop", [Compared.column("shop"), Compared.column("order_no")]),
        ])
        let entry = Annotated.entry(
            "shop.Orders (shop, no)", at: Annotated.constraint(nil, ["shop", "order_no"], of: "Lines", in: "shop"), field: .refersTo
        )
        let shop = try Annotated(.mysql)
        let merge = try shop.annotations.merge(Annotated.file([entry], engine: .mysql), in: now)
        #expect(merge.added.map(\.place) == [Annotated.constraint(nil, ["shop", "order_no"], of: "lines", in: "shop")])
        #expect(merge.added.map(\.value) == ["shop.orders (shop, no)"] && merge.withoutObject == 0)
    }

    @Test func targetsGetTheSchemaThatTheirTablesHaveHere() throws {
        let now = Compared.snapshot(.mysql, [
            Compared.table("customers", in: "shop", [Compared.column("id", key: true)]),
            Compared.table("orders", in: "shop", [Compared.column("customer_id")]),
        ])
        let place = Annotated.place("Orders", "Customer_ID", in: "shop_test")
        let entries = [
            Annotated.entry("shop_test.Customers (ID)", at: place, field: .refersTo),
            Annotated.entry("other.people (id)\nshop_test.gone (id)", at: place, field: .refersNotTo, state: .dismissed),
        ]
        let merge = try Annotated(.mysql).annotations.merge(Annotated.file(entries, engine: .mysql), in: now)
        #expect(merge.schemas == ["shop_test": "shop"])
        #expect(Set(merge.added.map(\.value)) == ["shop.customers (id)", "other.people (id)\nshop.gone (id)"])
        #expect(merge.added.allSatisfy { $0.place == Annotated.place("orders", "customer_id", in: "shop") })
    }
}
