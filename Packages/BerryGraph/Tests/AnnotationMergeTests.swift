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
            Annotated.index("orders_note", in: "prod"), Annotated.index("gone", of: "Orders", in: "prod"),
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
}
