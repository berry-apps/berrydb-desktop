import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

/// Names and descriptions of made-up tables, and a store that keeps them.
struct Annotated {
    typealias Place = SchemaAnnotation.Place

    static let now = Date(timeIntervalSince1970: 1_000_000)
    static let later = now.addingTimeInterval(3_600)

    static func place(_ table: String = "orders", _ column: String? = nil, in schema: String? = "public", kind: String = "table") -> Place {
        Place(object: SchemaObjectKey(database: schema, name: table, kind: kind), column: column)
    }

    static func entry(
        _ value: String, at place: Place = Annotated.place(), field: SchemaAnnotation.Field = .displayName, state: SchemaAnnotation.State = .confirmed,
        source: SchemaAnnotation.Source = .person, author: String? = "An", date: Date = Annotated.now, seen: AnnotationFacts? = nil, more: String? = nil
    ) -> SchemaAnnotation {
        SchemaAnnotation(
            place: place, field: field, value: value, state: state, source: source, author: author, changedAt: date, seen: seen, more: more
        )
    }

    static func file(_ entries: [SchemaAnnotation], engine: SchemaSnapshot.Engine = .postgres) -> AnnotationFile.Contents {
        AnnotationFile.Contents(engine: engine, database: nil, annotations: entries)
    }

    let store: BerryStore
    let engine: SchemaSnapshot.Engine
    let profile = UUID()
    let annotations: SchemaAnnotations

    init(_ engine: SchemaSnapshot.Engine = .postgres, catalog: String? = nil, collation: String? = nil, _ entries: [SchemaAnnotation] = []) throws {
        store = try BerryStore(path: ":memory:")
        self.engine = engine
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        annotations = SchemaAnnotations(store: store, profileID: profile, catalog: catalog, engine: engine, collation: collation)
        try save(entries)
    }

    /// As another window has them.
    func opened(_ catalog: String?, collation: String? = nil) -> SchemaAnnotations {
        SchemaAnnotations(store: store, profileID: profile, catalog: catalog, engine: engine, collation: collation)
    }

    /// Of any state, which a person cannot give them.
    func save(_ entries: [SchemaAnnotation]) throws {
        #expect(try annotations.apply(annotations.merge(Self.file(entries, engine: engine))) == entries.count)
    }

    static func edit(
        _ value: String, at place: Place = Annotated.place(), field: SchemaAnnotation.Field = .displayName, over former: String? = nil
    ) -> SchemaAnnotations.Edit {
        SchemaAnnotations.Edit(place: place, field: field, value: value, former: former)
    }

    /// - Parameter former: what the entry has, or nothing gets saved.
    func confirm(
        _ value: String, over former: String? = nil, at place: Place = Annotated.place(), seen: AnnotationFacts? = nil,
        date: Date = Annotated.later
    ) throws {
        let edit = Self.edit(value, at: place, over: former)
        #expect(try annotations.confirm([edit], by: "Binh", seen: seen.map { [place: $0] } ?? [:], at: date).isEmpty)
    }

    func values(_ annotations: SchemaAnnotations? = nil) throws -> [String] { try (annotations ?? self.annotations).all().map(\.value) }
}

@Suite("Names and descriptions of tables and columns")
struct SchemaAnnotationsTests {
    private typealias Refusal = SchemaAnnotations.Refusal

    // MARK: What makes a confirmation out of date

    private func orders(
        type: String = "integer", nullable: Bool = false, key: Bool = false, comment: String? = nil, further: [SchemaDefinition.Column] = []
    ) -> SchemaSnapshot.Object {
        var total = TableRules.Column(name: "total")
        total.comment = comment
        return Compared.table(
            "orders", [Compared.column("id", key: true), Compared.column("total", type, nullable: nullable, key: key)] + further,
            rules: TableRules(columns: total.isPlain ? [] : [total])
        )
    }

    private func facts(_ object: SchemaSnapshot.Object, _ column: String?) -> AnnotationFacts {
        AnnotationFacts(object, column: column, on: .postgres)
    }

    @Test func confirmationsGoOutOfDate() {
        let (column, table) = (facts(orders(), "total"), facts(orders(), nil))
        func changed(_ object: SchemaSnapshot.Object) -> [Set<AnnotationFacts.Fact>?] {
            [facts(object, "total").changed(since: column, engine: .postgres), facts(object, nil).changed(since: table, engine: .postgres)]
        }
        #expect(changed(orders()) == [[], []])
        #expect(changed(orders(type: "bigint")) == [[.type], []])
        #expect(changed(orders(comment: "In cents")) == [[.comment], []])
        #expect(changed(orders(key: true)) == [[], [.primaryKey]])
        #expect(changed(orders(nullable: true)) == [[], []])
        #expect(changed(orders(further: [Compared.column("note", "text")])) == [[], []])
    }

    @Test func onlyWhatIsKnownOnBothSidesIsCompared() {
        let seen = AnnotationFacts(type: "nvarchar(50)")
        var short = orders(type: "nvarchar")
        short.unrecorded = ["type_length", "columns"]
        #expect(facts(short, "total") == AnnotationFacts())
        #expect(facts(short, "total").changed(since: seen, engine: .sqlserver) == nil)
        // The name of this type says all of it.
        var whole = orders(type: "int")
        whole.unrecorded = ["type_length"]
        #expect(facts(whole, "total").changed(since: seen, engine: .sqlserver) == [.type])

        let unread = Compared.table("orders", [], unread: .noAnswer)
        #expect(facts(unread, "total") == AnnotationFacts() && facts(unread, nil) == AnnotationFacts())
        // Not even an empty comment is claimed for a column that is not there.
        #expect(facts(orders(), "gone") == AnnotationFacts())
        var refused = TableRules.Column(name: "total")
        refused.unknown = ["comment"]
        let rules = TableRules(columns: [refused])
        #expect(facts(Compared.table("orders", [Compared.column("total")], rules: rules), "total").comment == nil)
    }

    @Test func theCommentOfATableIsComparedWhereItWasRead() throws {
        func commented(_ comment: String?) -> AnnotationFacts { facts(Compared.described(orders(), comment), nil) }
        #expect(commented("Sales").changed(since: commented(""), engine: .postgres) == [.comment])
        #expect(commented("Sales").changed(since: commented("Sales"), engine: .postgres) == [])
        // A schema stored before comments of tables were read has none.
        #expect(commented("Sales").changed(since: commented(nil), engine: .postgres) == [] && commented(nil).comment == nil)

        let shop = try Annotated()
        try shop.confirm("Orders", seen: commented(""))
        try shop.annotations.noteComments([(Annotated.place(), "Sales")])
        #expect(try shop.annotations.all().first?.seen == commented("Sales"))
    }

    /// PostgreSQL leaves out a schema in the search path of the account.
    @Test func theSearchPathChangesNoType() {
        #expect(AnnotationFacts(type: "shop.status").changed(since: AnnotationFacts(type: "status"), engine: .postgres) == [])
        #expect(AnnotationFacts(type: "shop.status").changed(since: AnnotationFacts(type: "old.status"), engine: .postgres) == [.type])
    }

    /// A server gives the length of a type apart, and passwords as they are.
    @Test func sameFactsFromTheServerAndTheStore() {
        var address = TableRules.Column(name: "address")
        address.comment = "password=hunter2"
        let rules = TableRules(columns: [address])
        let columns = [
            ColumnInfo(name: "id", declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: true),
            ColumnInfo(name: "address", declaredType: "nvarchar", isNullable: true, defaultValue: nil, isPrimaryKey: false, exactType: "nvarchar(50)"),
        ]
        let detail = TableDetail(ref: TableRef(database: "dbo", name: "orders"), columns: columns, indexes: [], foreignKeys: [])
        let stored = Compared.table(
            "orders", in: "dbo", [Compared.column("id", "int", key: true), Compared.column("address", "nvarchar(50)", nullable: true)],
            rules: rules.withoutPasswords()
        )
        for column in [nil, "id", "address"] {
            let read = AnnotationFacts(detail, rules, column: column, on: .postgres)
            #expect(read == facts(stored, column) && read != AnnotationFacts(), "\(column ?? "table")")
        }
        #expect(AnnotationFacts(detail, nil, column: "id", on: .postgres) == AnnotationFacts(type: "int"))
    }

    @Test func theQueryOfAViewIsComparedWithoutItsHead() {
        func typed(_ query: String) -> AnnotationFacts {
            AnnotationFacts(Compared.view("big", query), column: nil, on: .sqlserver)
        }
        let seen = typed("CREATE VIEW big AS SELECT id FROM orders")
        #expect(seen.primaryKey == nil && seen.queryVersion == nil)
        #expect(typed("CREATE   VIEW [dbo].[big] AS SELECT id FROM orders").changed(since: seen, engine: .sqlserver) == [])
        #expect(typed("CREATE VIEW big AS SELECT id FROM invoices").changed(since: seen, engine: .sqlserver) == [.query])
    }

    /// One view as PostgreSQL 14.25 and 16.16 write it.
    @Test func theQueryOfAViewIsNotComparedBetweenReleases() {
        func written(_ query: String, by release: String?, _ engine: SchemaSnapshot.Engine = .postgres) -> AnnotationFacts {
            AnnotationFacts(Compared.view("big", query, release: release), column: nil, on: engine)
        }
        let old = " SELECT t.id,\n    t.a\n   FROM public.t;", new = " SELECT id,\n    a\n   FROM public.t;"
        #expect(written(new, by: "16").queryVersion == "16")
        #expect(written(new, by: "16").changed(since: written(old, by: "14"), engine: .postgres) == nil)
        #expect(written(new, by: "16").changed(since: written(old, by: "16"), engine: .postgres) == [.query])
        #expect(written(new, by: "16").changed(since: written(new, by: "16"), engine: .postgres) == [])
        #expect(written(new, by: "8.4", .mysql).changed(since: written(old, by: "8.0", .mysql), engine: .mysql) == nil)
        // Without a release it is not known who wrote it.
        for engine in [SchemaSnapshot.Engine.postgres, .mysql, .mariadb] { #expect(written(new, by: nil, engine) == AnnotationFacts()) }
        #expect(written(new, by: "16").changed(since: AnnotationFacts(query: written(new, by: "16").query), engine: .postgres) == nil)
    }

    /// MySQL 8.0.19 stopped writing the display width
    /// (https://dev.mysql.com/doc/relnotes/mysql/8.0/en/news-8-0-19.html).
    @Test func theSameTypeInAnotherSpellingIsNoChange() {
        func changed(_ now: String, _ then: String, _ engine: SchemaSnapshot.Engine) -> Set<AnnotationFacts.Fact>? {
            AnnotationFacts(type: now).changed(since: AnnotationFacts(type: then), engine: engine)
        }
        #expect(changed("int", "int(11)", .mysql) == [] && changed("bigint unsigned", "bigint(20) unsigned", .mariadb) == [])
        #expect(changed("int", "tinyint(1)", .mysql) == [.type] && changed("varchar(20)", "varchar(10)", .mysql) == [.type])
        #expect(changed("INTEGER", "integer", .sqlite) == [])
    }

    // MARK: Confirming

    @Test func aPersonConfirmsTheirOwnWords() throws {
        let seen = AnnotationFacts(type: "integer")
        let total = Annotated.place("orders", "total")
        let shop = try Annotated(.postgres, [Annotated.entry(
            "Sum", at: total, state: .suggested, source: .rule, author: nil, more: #"{"rank":2,"seen":{"unit":"cent"}}"#
        )])
        try shop.confirm("  Total\u{202E} ", over: "Sum", at: total, seen: seen)

        let saved = try #require(try shop.annotations.all().first)
        #expect(try shop.annotations.all().count == 1)
        #expect(saved == Annotated.entry("Total", at: total, author: "Binh", date: Annotated.later, seen: seen))
    }

    /// Beside what was seen, as a file counts them.
    @Test func unknownKeysThatWouldNotFitAFileAreNotTaken() throws {
        var entry = Annotated.entry("Orders", seen: AnnotationFacts(type: String(repeating: "x", count: 60_000)))
        let long = #"{"note":"\#(String(repeating: "y", count: 50_000))"}"#, short = #"{"note":"y"}"#
        entry.keepUnknownKeys(of: Annotated.entry("Orders", more: long))
        #expect(entry.more == nil)
        entry.keepUnknownKeys(of: Annotated.entry("Orders", more: short))
        #expect(entry.more == short)
        entry.seen = nil
        entry.keepUnknownKeys(of: Annotated.entry("Orders", more: long))
        // Its own key stays.
        #expect(entry.more == short)
    }

    /// Who checked one text says nothing about the next.
    @Test func unknownKeysGoWithTheValue() throws {
        let shop = try Annotated(.postgres, [Annotated.entry("Orders", more: #"{"reviewed_by":"Binh","seen":{"unit":"cent"}}"#)])
        try shop.confirm("Orders", over: "Orders")
        #expect(try shop.annotations.all().map(\.more) == [#"{"reviewed_by":"Binh"}"#])
        try shop.confirm("Sales", over: "Orders")
        #expect(try shop.annotations.all().map(\.more) == [nil])
    }

    @Test func suggestionFromAFileNeverReplacesAConfirmation() throws {
        let shop = try Annotated()
        try shop.confirm("Orders", date: Annotated.now)
        for source in [SchemaAnnotation.Source.rule, .assistant, .init(rawValue: "team")] {
            let entry = Annotated.entry("Sales", state: .confirmed, source: source, date: Annotated.later)
            let data = try AnnotationFile.data(of: [entry], engine: .postgres, database: nil, withAuthors: true).data
            let file = try AnnotationFile.contents(from: data)
            #expect(file.annotations.map(\.state) == [.suggested])
            let merge = try shop.annotations.merge(file)
            #expect(merge.unchanged == 1 && merge.saves == 0 && merge.conflicts.isEmpty)
        }
    }

    @Test func emptyValueRemovesTheEntry() throws {
        let shop = try Annotated()
        func confirm(_ edits: SchemaAnnotations.Edit...) throws {
            #expect(try shop.annotations.confirm(edits, by: nil, seen: [:], at: Annotated.now).isEmpty)
        }
        try confirm(Annotated.edit("Orders"), Annotated.edit("What was sold", field: .description))
        try shop.confirm(" \n", over: "Orders")
        #expect(try shop.values() == ["What was sold"])
        // Removed and given again at once.
        try confirm(Annotated.edit("", field: .description, over: "What was sold"), Annotated.edit("Sales", field: .description))
        #expect(try shop.values() == ["Sales"])
        #expect(try shop.annotations.all().first?.author == nil)
    }

    /// Two windows showed the same text.
    @Test func aTextThatWasChangedMeanwhileIsNotOverwritten() throws {
        let seen = AnnotationFacts(type: "integer"), total = Annotated.place("orders", "total"), note = Annotated.place("orders", "note")
        let shop = try Annotated(.postgres, [Annotated.entry("Total", at: total), Annotated.entry("Note", at: note)])
        try shop.confirm("Total with tax", over: "Total", at: total)
        try shop.confirm("", over: "Note", at: note)
        let stored = try shop.annotations.all()

        let edits = [
            Annotated.edit("Net total", at: total, over: "Total"), Annotated.edit("Remark", at: note, over: "Note"), Annotated.edit("Orders"),
        ]
        let conflicts = try shop.annotations.confirm(edits, by: "An", seen: [total: seen], at: Annotated.later)
        #expect(conflicts.map(\.mine) == [stored.first, nil])
        #expect(conflicts.map(\.theirs.value) == ["Net total", "Remark"] && conflicts.map(\.id.place) == [total, note])
        #expect(conflicts.first?.theirs == Annotated.entry("Net total", at: total, date: Annotated.later, seen: seen))
        #expect(try Set(shop.values()) == ["Total with tax", "Orders"])

        // Removing counts too, and so does a text where there was none.
        let again = [Annotated.edit("", at: total, over: "Total"), Annotated.edit("Sales")]
        #expect(try shop.annotations.confirm(again, by: "An", seen: [:], at: Annotated.later).count == 2)
        // Both wrote the same.
        try shop.confirm("Total with tax", over: "Total", at: total)
        try shop.confirm("", over: "Note", at: note)
        try shop.confirm("Net total", over: "Total with tax", at: total)
        #expect(try Set(shop.values()) == ["Net total", "Orders"])
    }

    @Test func aTextThatDoesNotFitIsRefused() throws {
        let shop = try Annotated()
        #expect(throws: Refusal.tooLong(limit: 200)) { try shop.confirm(String(repeating: "x", count: 201)) }
        #expect(throws: Refusal.notOneLine) { try shop.confirm("Orders\nSales") }
        #expect(throws: Refusal.unnamed) { try shop.confirm("Nothing", at: Annotated.place("orders", "")) }
        #expect(throws: Refusal.tooLong(limit: 10_000)) {
            let long = String(repeating: "x", count: 10_001)
            let edits = [Annotated.edit("Orders"), Annotated.edit(long, field: .description)]
            _ = try shop.annotations.confirm(edits, by: nil, seen: [:], at: Annotated.now)
        }
        #expect(try shop.values().isEmpty)
        try shop.confirm(String(repeating: "x", count: 200))
        #expect(try shop.values().count == 1)
    }

    // MARK: Undoing

    /// What brings `before` back after a change to one place.
    private func reversal(_ place: Annotated.Place, _ shop: Annotated, to before: [SchemaAnnotation]) throws -> SchemaAnnotations.Reversal {
        let left = try shop.annotations.all().first { $0.place == place }
        return SchemaAnnotations.Reversal(place: place, field: .displayName, left: left, former: before.first { $0.place == place })
    }

    @Test func undoingBringsBackMoreThanTheText() throws {
        let orders = Annotated.place(), id = Annotated.place("orders", "id"), total = Annotated.place("orders", "total")
        let shop = try Annotated(.postgres, [
            Annotated.entry("Order", state: .suggested, source: .rule, author: nil, more: #"{"score":3}"#),
            Annotated.entry("Number", at: id, seen: AnnotationFacts(type: "integer")),
        ])
        let before = try shop.annotations.all()
        try shop.confirm("Sales order", over: "Order", at: orders)
        try shop.confirm("", over: "Number", at: id)
        try shop.confirm("Total", at: total)
        let steps = try [orders, id, total].map { try reversal($0, shop, to: before) }
        #expect(steps.map { $0.left == nil } == [false, true, false] && steps.map { $0.former == nil } == [false, false, true])

        #expect(try shop.annotations.putBack(steps).isEmpty)
        let after = try shop.annotations.all()
        #expect(after.count == 2 && before.allSatisfy { after.contains($0) })
    }

    /// The steps fit what is stored: a text without its hidden characters, and
    /// a date to the millisecond.
    @Test func aConfirmationSaysHowToUndoIt() throws {
        let orders = Annotated.place(), id = Annotated.place("orders", "id"), total = Annotated.place("orders", "total")
        let shop = try Annotated(.postgres, [Annotated.entry("Number", at: id), Annotated.entry("Theirs", at: total)])
        let before = try shop.annotations.all()
        let result = try shop.annotations.confirmReversibly(
            [
                Annotated.edit("One row\r\nfor each \u{202E}order", at: orders, field: .description), Annotated.edit("", at: id, over: "Number"),
                Annotated.edit("Key", at: id), Annotated.edit("Mine", at: total, over: "Seen"),
            ],
            by: "Binh", seen: [id: AnnotationFacts(type: "integer")], at: Date(timeIntervalSince1970: 1_797_768_000.123_456_7)
        )
        #expect(result.conflicts.map(\.theirs.value) == ["Mine"])
        #expect(result.steps.map(\.left?.value) == ["One row\nfor each order", "Key"] && result.steps.map(\.former?.value) == [nil, "Number"])
        let left = try shop.annotations.all().filter { $0.place != total }
        #expect(left.count == 2 && left.allSatisfy { entry in result.steps.contains { $0.left == entry } })

        #expect(try shop.annotations.putBack(result.steps).isEmpty)
        #expect(try shop.annotations.all() == before)
    }

    @Test func undoingLeavesWhatWasChangedMeanwhile() throws {
        let orders = Annotated.place(), id = Annotated.place("orders", "id"), total = Annotated.place("orders", "total")
        let shop = try Annotated(.postgres, [Annotated.entry("Number", at: id)])
        let before = try shop.annotations.all()
        try shop.confirm("Order", at: orders)
        try shop.confirm("", over: "Number", at: id)
        try shop.confirm("Total", at: total)
        let steps = try [orders, id, total].map { try reversal($0, shop, to: before) }
        // The same words again, by another person, are a change as well.
        try shop.confirm("Order", over: "Order", at: orders, date: Annotated.later.addingTimeInterval(60))
        try shop.confirm("Key", at: id)

        #expect(try shop.annotations.putBack(steps) == Array(steps.prefix(2)))
        #expect(try shop.values().sorted() == ["Key", "Order"])
    }

    /// A comment that was written from here moves the mark alone.
    @Test func undoingGoesOnAfterACommentWasWritten() throws {
        func seen(_ comment: String) -> AnnotationFacts { AnnotationFacts(type: "integer", comment: AnnotationFacts.mark(ofComment: comment)) }
        let id = Annotated.place("orders", "id"), total = Annotated.place("orders", "total")
        let shop = try Annotated(.postgres, [Annotated.entry("Number", at: id, seen: seen(""))])
        let before = try shop.annotations.all()
        try shop.confirm("Order number", over: "Number", at: id, seen: seen(""))
        try shop.confirm("Total", at: total, seen: seen(""))
        let steps = try [id, total].map { try reversal($0, shop, to: before) }
        try shop.annotations.noteComments([(id, "Order number"), (total, "Total")])

        #expect(try shop.annotations.putBack(steps).isEmpty)
        // The earlier text is as it was, beside the comment of now.
        #expect(try shop.annotations.all() == [Annotated.entry("Number", at: id, seen: seen("Order number"))])
    }

    /// The entry keeps the spelling that it was given.
    @Test func undoingFindsATextInAnotherSpelling() throws {
        let stored = Annotated.place("orders", "ITEM_CD", in: "shop"), shown = Annotated.place("orders", "item_cd", in: "shop")
        let shop = try Annotated(.mysql, [Annotated.entry("Item", at: stored)])
        let former = Annotated.entry("Item", at: shown)
        try shop.confirm("Item code", over: "Item", at: shown)
        let left = try #require(try shop.annotations.all().first).moved(to: shown)
        let step = SchemaAnnotations.Reversal(place: shown, field: .displayName, left: left, former: former)
        #expect(try shop.annotations.putBack([step]).isEmpty)
        #expect(try shop.annotations.all() == [Annotated.entry("Item", at: stored)])
    }

    @Test func undoingIsDoneWholeOrNotAtAll() throws {
        let orders = Annotated.place(), id = Annotated.place("orders", "id")
        let shop = try Annotated()
        try shop.confirm("Order", at: orders)
        let saved = try shop.annotations.all()
        let refused = Annotated.entry("Number", at: id, date: .distantPast)
        let steps = [
            try reversal(orders, shop, to: []), SchemaAnnotations.Reversal(place: id, field: .displayName, left: nil, former: refused),
        ]
        #expect(throws: SchemaAnnotationRefusal.date) { try shop.annotations.putBack(steps) }
        #expect(try shop.annotations.all() == saved)
    }

    // MARK: Case of names

    @Test func theCaseOfANameCountsWhereTheEngineTellsItApart() throws {
        for (engine, collation, isOne) in [
            (SchemaSnapshot.Engine.postgres, nil, false), (.mysql, nil, false), (.sqlite, nil, true), (.sqlserver, nil, false),
            (.sqlserver, "Latin1_General_CI_AS", true), (.sqlserver, "Latin1_General_CS_AS", false),
        ] as [(SchemaSnapshot.Engine, String?, Bool)] {
            let shop = try Annotated(engine, collation: collation)
            try shop.confirm("Buyer", at: Annotated.place("orders", "Customer", in: "shop"))
            try shop.confirm("Client", over: isOne ? "Buyer" : nil, at: Annotated.place("Orders", "customer", in: "Shop"))
            #expect(try shop.values().count == (isOne ? 1 : 2), "\(engine) \(collation ?? "")")
            let file = Annotated.file([Annotated.entry("Payer", at: Annotated.place("ORDERS", "CUSTOMER", in: "SHOP"))], engine: engine)
            let merge = try shop.annotations.merge(file)
            #expect(merge.conflicts.count == (isOne ? 1 : 0) && merge.added.count == (isOne ? 0 : 1), "\(engine) \(collation ?? "")")
        }
    }

    /// A profile and its server can write the name of a database differently.
    @Test func theCaseOfADatabaseCountsLikeThatOfOtherNames() throws {
        let ci = "Latin1_General_CI_AS"
        let server = try Annotated(.sqlserver, catalog: "Shop", collation: ci)
        try server.confirm("Orders")
        #expect(try server.values(server.opened("shop", collation: ci)) == ["Orders"])
        let edit = Annotated.edit("Sales", over: "Orders")
        #expect(try server.opened("shop", collation: ci).confirm([edit], by: nil, seen: [:], at: Annotated.later).isEmpty)
        #expect(try server.values() == ["Sales"])
        #expect(try server.store.annotatedCatalogs(profileID: server.profile).map { $0.catalog } == ["Shop"])

        let postgres = try Annotated(.postgres, catalog: "Shop")
        try postgres.confirm("Orders")
        #expect(try postgres.values(postgres.opened("shop")).isEmpty)
    }

    /// MySQL on Linux keeps both as tables, and one of them can be without
    /// entries. The columns of a table never differ in case alone.
    @Test func tablesOfMySQLThatDifferInCaseStayTwo() throws {
        let place = Annotated.place("orders", "total", in: "shop"), other = Annotated.place("Orders", "total", in: "shop")
        for engine in [SchemaSnapshot.Engine.mysql, .mariadb] {
            let shop = try Annotated(engine, [Annotated.entry("Total", at: place, seen: AnnotationFacts(type: "int"))])
            let before = try shop.annotations.all()
            try shop.confirm("", at: other)
            #expect(try shop.annotations.move(other, to: Annotated.place("Orders", "sum", in: "shop")) == 0)
            let changes: [SchemaChange] = [
                .renameColumn(TableRef(database: "shop", name: "Orders"), from: "total", to: "sum"),
                .renameTable(TableRef(database: "shop", name: "Orders"), to: "sales"),
            ]
            #expect(try shop.annotations.follow(changes).isEmpty)
            try shop.annotations.noteComments([(other, "In cents")])
            #expect(try shop.annotations.all() == before)

            try shop.confirm("Old total", at: other)
            #expect(try Set(shop.values()) == ["Total", "Old total"])
            let file = Annotated.file([Annotated.entry("Sum", at: Annotated.place("ORDERS", "total", in: "shop"))], engine: engine)
            #expect(try shop.annotations.merge(file).added.count == 1)

            try shop.confirm("Sum", over: "Total", at: Annotated.place("orders", "Total", in: "shop"))
            #expect(try Set(shop.values()) == ["Sum", "Old total"])
        }
    }

    /// A table is gone although one is left that differs in case.
    @Test func aTableOfMySQLIsLookedForAsItIsWritten() throws {
        let shop = try Annotated(.mysql, [Annotated.entry("Old orders", at: Annotated.place("Orders", in: "shop"))])
        let now = Compared.snapshot(.mysql, [Compared.table("orders", in: "shop", [Compared.column("id")])])
        let found = try shop.annotations.unattached(in: now)
        #expect(found.map { $0.place } == [Annotated.place("Orders", in: "shop")])
        #expect(found.map { $0.candidate } == [Annotated.place("orders", in: "shop")])
    }

    /// MySQL on Linux keeps both as tables.
    @Test func theSameSpellingComesFirst() throws {
        let shop = try Annotated(.mysql, [
            Annotated.entry("Old orders", at: Annotated.place("Orders", in: "shop")), Annotated.entry("Orders", at: Annotated.place("orders", in: "shop")),
        ])
        try shop.confirm("Sales", over: "Orders", at: Annotated.place("orders", in: "shop"))
        #expect(try Set(shop.values()) == ["Old orders", "Sales"])
    }

    // MARK: One object

    @Test func namesOfOneObjectAreFoundInAnotherCase() throws {
        let entries = [
            Annotated.entry("Orders"), Annotated.entry("Total", at: Annotated.place("orders", "total")),
            Annotated.entry("Bills", at: Annotated.place("invoices")),
        ]
        func names(_ table: String, _ column: String, on engine: SchemaSnapshot.Engine) throws -> [String?] {
            let found = try Annotated(engine, entries).annotations.annotations(of: Annotated.place(table).object)
            return [found[nil, .displayName]?.value, found[column, .displayName]?.value, found[column, .description]?.value]
        }
        #expect(try names("orders", "total", on: .postgres) == ["Orders", "Total", nil])
        #expect(try names("Orders", "total", on: .postgres) == [nil, nil, nil])
        #expect(try names("ORDERS", "Total", on: .sqlite) == ["Orders", "Total", nil])
        // These can keep both tables, and never two such columns.
        #expect(try names("ORDERS", "total", on: .mysql) == [nil, nil, nil])
        #expect(try names("orders", "Total", on: .mysql) == ["Orders", "Total", nil])
    }

    @Test func namesTellWhetherTheConnectionLedElsewhere() throws {
        let shop = try Annotated(.postgres, catalog: "shop", [Annotated.entry("Orders"), Annotated.entry("Total", at: Annotated.place("orders", "total"))])
        #expect(try !shop.annotations.annotations(of: Annotated.place().object).hasSomeFromElsewhere)
        var connection = try #require(try shop.store.connectionProfile(id: shop.profile))
        connection.host = "db.example.com"
        try shop.store.save(connection)
        try shop.confirm("Purchases", over: "Orders")
        let found = try shop.annotations.annotations(of: Annotated.place().object)
        #expect(found["total", .displayName]?.isFromElsewhere == true && found[nil, .displayName]?.isFromElsewhere == false)
        #expect(found[nil, .displayName]?.value == "Purchases")
        #expect(try shop.annotations.all().filter(\.isFromElsewhere).map(\.value) == ["Total"])
    }

    /// The mark says nothing about the text, so an entry with it is still the
    /// one that is stored, and it stays with one that is found in a schema.
    @Test func anEntryFromElsewhereIsTheSameEntry() throws {
        let shop = try Annotated(.sqlite, catalog: nil, [Annotated.entry("Orders", at: Annotated.place(in: nil))])
        let before = try shop.annotations.all()
        var connection = try #require(try shop.store.connectionProfile(id: shop.profile))
        connection.host = "db.example.com"
        try shop.store.save(connection)
        let after = try shop.annotations.all()
        #expect(before.map(\.isFromElsewhere) == [false] && after.map(\.isFromElsewhere) == [true] && before == after)

        let table = SchemaSnapshot.Object(key: Annotated.place("ORDERS", in: nil).object, definition: nil, rules: nil)
        let schema = SchemaSnapshot(engine: .sqlite, version: "", readAt: Annotated.now, schemas: [], objects: [table])
        let placed = schema.placing(after).here
        #expect(placed.map(\.place.object.name) == ["ORDERS"] && placed.map(\.isFromElsewhere) == [true])

        // What a person saw is compared with what is stored.
        #expect(try shop.annotations.remove(after) == 0 && shop.annotations.all().isEmpty)
    }

    @Test func namesOfAnotherDatabaseAreOfferedForWhatIsHere() throws {
        let old = try Annotated(.postgres, catalog: "shop_old", [
            Annotated.entry("Orders"), Annotated.entry("Total", at: Annotated.place("orders", "total")),
            Annotated.entry("Bills", at: Annotated.place("invoices")),
        ])
        let new = old.opened("shop")
        let objects = [Annotated.place("orders").object, Annotated.place("people").object]
        let kept = try new.keptElsewhere(for: objects)
        #expect(kept.map { $0.catalog } == ["shop_old"] && kept.flatMap { $0.annotations }.map(\.value) == ["Orders", "Total"])
        #expect(try new.keptElsewhere(for: [Annotated.place("people").object]).isEmpty)
        #expect(try new.confirm([Annotated.edit("Staff", at: Annotated.place("people"))], by: nil, seen: [:], at: Annotated.now).isEmpty)
        #expect(try new.keptElsewhere(for: objects).isEmpty)
        #expect(try old.annotations.keptElsewhere(for: objects).isEmpty)
    }

    // MARK: Moving

    @Test func followsARenameOfATableAndAColumn() throws {
        let shop = try Annotated(.postgres, [
            Annotated.entry("Orders", seen: AnnotationFacts(primaryKey: ["shop", "id"])),
            Annotated.entry("Number", at: Annotated.place("orders", "id")), Annotated.entry("Bills", at: Annotated.place("invoices")),
            Annotated.entry("Archive", at: Annotated.place("orders", in: "archive")),
        ])
        let (old, new) = (TableRef(database: "public", name: "orders"), TableRef(database: "public", name: "sales"))
        #expect(try shop.annotations.follow([.renameTable(old, to: "sales"), .renameColumn(new, from: "id", to: "number")]).isEmpty)

        let entries = try shop.annotations.all()
        #expect(Set(entries.map(\.place)) == [
            Annotated.place("sales"), Annotated.place("sales", "number"), Annotated.place("invoices"), Annotated.place("orders", in: "archive"),
        ])
        #expect(entries.first { $0.value == "Number" }?.place == Annotated.place("sales", "number"))
        #expect(entries.first { $0.value == "Orders" }?.seen?.primaryKey == ["number", "shop"])
        #expect(entries.allSatisfy { $0.changedAt == Annotated.now })
    }

    /// MySQL gives a column another type and name in one change, and swaps two
    /// names in one statement.
    @Test func followsColumnsThatSwapTheirNames() throws {
        let table = TableRef(database: "shop", name: "orders")
        let shop = try Annotated(.mysql, [
            Annotated.entry("First", at: Annotated.place("orders", "a", in: "shop")),
            Annotated.entry("Second", at: Annotated.place("orders", "b", in: "shop")),
        ])
        let inTheWay = try shop.annotations.follow([
            .renameColumn(table, from: "a", to: "b"),
            .alterColumn(table, from: ColumnSpec(name: "b", type: "int"), to: ColumnSpec(name: "a", type: "bigint")),
        ])
        #expect(try inTheWay.isEmpty && shop.annotations.all().allSatisfy { $0.state == .confirmed })
        #expect(try shop.annotations.all().map(\.place.column) == ["a", "b"])
        #expect(try shop.values() == ["Second", "First"])
    }

    @Test func renameToANameWithEntriesKeepsBoth() throws {
        let shop = try Annotated(.postgres, [
            Annotated.entry("Orders"), Annotated.entry("Number", at: Annotated.place("orders", "id")),
            Annotated.entry("Sales", at: Annotated.place("sales")),
        ])
        let inTheWay = try shop.annotations.follow([.renameTable(TableRef(database: "public", name: "orders"), to: "sales")])
        #expect(inTheWay == [Annotated.place("sales")])
        let entries = try shop.annotations.all()
        #expect(entries.map(\.value) == ["Orders", "Sales", "Number"])
        #expect(entries.map(\.place) == [Annotated.place(), Annotated.place("sales"), Annotated.place("sales", "id")])
        let now = Compared.snapshot(.postgres, [Compared.table("sales", [Compared.column("id")])])
        #expect(try shop.annotations.unattached(in: now).map { $0.place } == [Annotated.place()])
    }

    /// The type of the column is the same, so nothing else tells that the
    /// text was written about another one.
    @Test func aDroppedNameThatIsGivenAgainIsInDoubt() throws {
        let table = TableRef(database: "public", name: "orders"), seen = AnnotationFacts(type: "integer")
        let (old, new) = (Annotated.place("orders", "a"), Annotated.place("orders", "b"))
        let dropped = Annotated.entry("Dropped", at: new, seen: seen, more: #"{"rank":1,"seen":{"unit":"cent"}}"#)
        let doubted = Annotated.entry("Dropped", at: new, state: .suggested, more: #"{"rank":1}"#)
        let changes: [SchemaChange] = [.dropColumn(table, ColumnSpec(name: "b", type: "integer")), .renameColumn(table, from: "a", to: "b")]
        let named = Annotated.entry("Kept", at: old, seen: seen), described = Annotated.entry("Of a", at: old, field: .description, seen: seen)
        for own in [[], [named], [described]] {
            let shop = try Annotated(.postgres, own + [dropped])
            #expect(try shop.annotations.follow(changes) == [new])
            let entries = try shop.annotations.all()
            #expect(entries.count == own.count + 1 && entries.contains(doubted))
            #expect(entries.filter { $0.value != "Dropped" }.allSatisfy { $0.state == .confirmed && $0.seen == seen })
        }
        // Dropped in an earlier edit, and with a third column behind it.
        let shop = try Annotated(.postgres, [named, dropped, Annotated.entry("Gone", at: Annotated.place("orders", "c"))])
        let chain: [SchemaChange] = [.renameColumn(table, from: "b", to: "c"), .renameColumn(table, from: "a", to: "b")]
        #expect(try Set(shop.annotations.follow(chain)) == [new, Annotated.place("orders", "c")])
        #expect(try shop.annotations.all().map(\.value) == ["Kept", "Dropped", "Gone"])
    }

    @Test func theNameOfADroppedTableIsInDoubtWithItsColumns() throws {
        let sales = Annotated.place("sales"), id = Annotated.place("sales", "id")
        let shop = try Annotated(.postgres, [
            Annotated.entry("Orders"), Annotated.entry("Sales", field: .description), Annotated.entry("Old", at: sales),
            Annotated.entry("Old number", at: id),
        ])
        #expect(try shop.annotations.follow([.renameTable(TableRef(database: "public", name: "orders"), to: "sales")]) == [sales, id])
        let entries = try shop.annotations.all()
        #expect(entries.filter { $0.state == .suggested }.map(\.value) == ["Old", "Old number"])
        #expect(entries.first { $0.value == "Sales" } == Annotated.entry("Sales", at: sales, field: .description))
    }

    @Test func movingSaysHowManyStay() throws {
        let shop = try Annotated(.postgres, [
            Annotated.entry("Orders"), Annotated.entry("Number", at: Annotated.place("orders", "id")),
            Annotated.entry("Sales", at: Annotated.place("sales")),
        ])
        #expect(try shop.annotations.move(Annotated.place(), to: Annotated.place("sales")) == 1)
        #expect(try shop.annotations.move(Annotated.place("sales", "id"), to: Annotated.place("sales", "number")) == 0)
        #expect(try shop.annotations.move(Annotated.place("gone"), to: Annotated.place("sales")) == 0)
        #expect(Set(try shop.annotations.all().map(\.place)) == [Annotated.place(), Annotated.place("sales"), Annotated.place("sales", "number")])
    }

    @Test func movingOnlySomeLeavesTheOthersOfTheTable() throws {
        let number = Annotated.place("orders", "id")
        let shop = try Annotated(.postgres, [
            Annotated.entry("Orders"), Annotated.entry("Bills of the shop", field: .description), Annotated.entry("Number", at: number),
        ])
        let texts = try shop.annotations.all().filter { $0.value == "Orders" }
        #expect(try shop.annotations.move(Annotated.place(), to: Annotated.place("sales"), only: texts) == 0)
        let places = Dictionary(try shop.annotations.all().map { ($0.value, $0.place) }, uniquingKeysWith: { first, _ in first })
        #expect(places == ["Orders": Annotated.place("sales"), "Bills of the shop": Annotated.place(), "Number": number])
    }

    @Test func theTextsOfAPlaceAreFoundInAnotherSpelling() throws {
        let total = Annotated.place("Orders", "Total", in: nil)
        let shop = try Annotated(.sqlite, [
            Annotated.entry("Orders", at: Annotated.place("orders", in: nil)), Annotated.entry("Sum", at: total),
            Annotated.entry("Bills", at: Annotated.place("invoices", in: nil)),
        ])
        let found = try shop.annotations.texts(at: [Annotated.place("ORDERS", in: nil), Annotated.place("orders", "total", in: nil)])
        #expect(found.map { Set($0.map(\.value)) } == [["Orders", "Sum"], ["Sum"]])
    }

    @Test func textsAreTakenOverFromAnotherDatabase() throws {
        let old = try Annotated(.postgres, catalog: "shop_old", [
            Annotated.entry("Orders"), Annotated.entry("Number", at: Annotated.place("orders", "id")),
        ])
        let new = old.opened("shop"), texts = try old.annotations.all()
        #expect(try new.confirm([Annotated.edit("Sales", at: Annotated.place("sales"))], by: nil, seen: [:], at: Annotated.now).isEmpty)
        let others = try new.ofOtherDatabases()
        #expect(others.map { $0.catalog } == ["shop_old"] && Set(others.flatMap { $0.annotations }.map(\.value)) == ["Orders", "Number"])

        // One has a text there already.
        #expect(try new.take(texts, from: "shop_old", to: Annotated.place("sales")) == 1)
        #expect(try Set(old.values(new)) == ["Sales", "Number"] && old.values() == ["Orders"])
        #expect(try new.all().first { $0.value == "Number" }?.place == Annotated.place("sales", "id"))
        #expect(try Annotated(.mysql, [Annotated.entry("Orders")]).annotations.ofOtherDatabases().isEmpty)
    }

    @Test func aTextThatChangedMeanwhileIsNotRemoved() throws {
        let total = Annotated.place("orders", "total")
        let shop = try Annotated(.postgres, catalog: "shop", [Annotated.entry("Orders"), Annotated.entry("Total", at: total)])
        let seen = try shop.annotations.all()
        try shop.confirm("Sum", over: "Total", at: total)
        #expect(try shop.opened("archive").remove(seen, from: "shop") == 1)
        #expect(try shop.values() == ["Sum"])
        #expect(try shop.annotations.remove(shop.annotations.all()) == 0)
        #expect(try shop.values().isEmpty)
    }

    @Test func aCommentWrittenFromHereIsNoChange() throws {
        let total = Annotated.place("orders", "total")
        let shop = try Annotated()
        try shop.confirm("Total", at: total, seen: facts(orders(), "total"))
        let after = facts(orders(comment: "In cents"), "total")
        #expect(try shop.annotations.all().first?.seen.flatMap { after.changed(since: $0, engine: .postgres) } == [.comment])

        try shop.annotations.noteComments([(total, "In cents"), (Annotated.place("orders", "note"), "Free text")])
        #expect(try shop.annotations.all().first?.seen.flatMap { after.changed(since: $0, engine: .postgres) } == [])
        try shop.annotations.noteComments([(total, nil)])
        #expect(try shop.annotations.all().first?.seen == facts(orders(), "total"))
        #expect(try shop.annotations.all().first?.changedAt == Annotated.later)
    }

    // MARK: Entries without an object

    @Test func aRenamedTableIsOfferedAndNotTaken() throws {
        let shop = try Annotated(.postgres, ["id", "customer", "total"].map { Annotated.entry($0, at: Annotated.place("orders", $0)) })
        let now = Compared.snapshot(.postgres, [
            Compared.table("purchases", ["id", "customer", "total", "note"].map { Compared.column($0) }),
            Compared.table("people", ["id", "name"].map { Compared.column($0) }),
        ])
        let found = try shop.annotations.unattached(in: now)
        #expect(found.map { $0.place } == [Annotated.place()] && found.map { $0.candidate } == [Annotated.place("purchases")])
        #expect(found.map { $0.reason } == [.columns(3, of: 3)])
        #expect(try shop.annotations.all().allSatisfy { $0.place.object.name == "orders" })
    }

    @Test func aRenamedColumnIsOffered() throws {
        let integer = AnnotationFacts(type: "integer")
        var reasons: [PlaceReason?] = []
        func candidates(_ columns: [SchemaDefinition.Column]) throws -> [String?] {
            let shop = try Annotated(.postgres, [
                Annotated.entry("Number", at: Annotated.place("orders", "id"), seen: integer),
                Annotated.entry("Buyer", at: Annotated.place("orders", "customer"), seen: integer),
            ])
            let found = try shop.annotations.unattached(in: Compared.snapshot(.postgres, [Compared.table("orders", columns)]))
            #expect(found.map { $0.place } == [Annotated.place("orders", "customer")])
            reasons = found.map { $0.reason }
            return found.map { $0.candidate?.column }
        }
        let id = Compared.column("id")
        // The only one without a name, whatever it is called.
        #expect(try candidates([id, Compared.column("buyer")]) == ["buyer"])
        #expect(reasons == [.onlyOneLeft])
        #expect(try candidates([id, Compared.column("buyer", "text")]) == [nil])
        #expect(try candidates([id, Compared.column("buyer"), Compared.column("total")]) == [nil])
        #expect(try candidates([id, Compared.column("total"), Compared.column("customer_id")]) == ["customer_id"])
        #expect(reasons == [.similarName])
    }

    @Test func entriesAreSortedByWhatASchemaHas() {
        let objects = [
            Compared.table("Orders", in: "dbo", [Compared.column("Id"), Compared.column("Total")]),
            Compared.table("hidden", in: "dbo", [], unread: .refused("")),
        ]
        var now = Compared.snapshot(.sqlserver, objects, collation: "Latin1_General_CI_AS")
        now.limitedTo = ["dbo"]
        let (here, gone, unknown) = now.placing([
            Annotated.entry("Sales", at: Annotated.place("orders", in: "DBO")),
            Annotated.entry("Number", at: Annotated.place("ORDERS", "id", in: "dbo")),
            Annotated.entry("Buyer", at: Annotated.place("Orders", "customer", in: "dbo")),
            Annotated.entry("Bills", at: Annotated.place("invoices", in: "DBO")),
            Annotated.entry("Secret", at: Annotated.place("hidden", in: "dbo")),
            Annotated.entry("Secret code", at: Annotated.place("hidden", "code", in: "dbo")),
            Annotated.entry("Old", at: Annotated.place("Orders", in: "archive")),
        ])
        #expect(here.map(\.place) == [
            Annotated.place("Orders", in: "dbo"), Annotated.place("Orders", "Id", in: "dbo"), Annotated.place("hidden", in: "dbo"),
        ])
        #expect(here.map(\.value) == ["Sales", "Number", "Secret"])
        #expect(gone.map(\.value) == ["Buyer", "Bills"] && gone.first?.place == Annotated.place("Orders", "customer", in: "dbo"))
        #expect(unknown.map(\.value) == ["Secret code", "Old"])

        // The same names where case counts.
        let strict = Compared.snapshot(.sqlserver, objects, collation: "Latin1_General_CS_AS").placing([
            Annotated.entry("Sales", at: Annotated.place("orders", in: "dbo")),
            Annotated.entry("Number", at: Annotated.place("Orders", "id", in: "dbo")),
        ])
        #expect(strict.here.isEmpty && strict.gone.map(\.value) == ["Sales", "Number"])
    }

    @Test func ofTwoEntriesForOnePlaceTheOneInItsSpellingCounts() {
        let now = Compared.snapshot(
            .sqlserver, [Compared.table("Orders", [Compared.column("Id")])], collation: "Latin1_General_CI_AS"
        )
        func values(_ entries: SchemaAnnotation...) -> [String] {
            let (here, gone, unknown) = now.placing(entries)
            #expect(gone.isEmpty && unknown.isEmpty)
            return here.map(\.value)
        }
        let lower = Annotated.entry("lower", at: Annotated.place("orders")), upper = Annotated.entry("upper", at: Annotated.place("ORDERS"))
        let exact = Annotated.entry("exact", at: Annotated.place("Orders"))
        let column = Annotated.entry("column", at: Annotated.place("orders", "ID"))
        let text = Annotated.entry("text", at: Annotated.place("orders"), field: .description)
        #expect(values(lower, column, exact, text) == ["exact", "column", "text"])
        #expect(values(exact, upper) == ["exact"])
        #expect(values(upper, lower) == ["upper"])
    }

    /// Each name of a column is looked up, and not compared with all others:
    /// that would be forty million comparisons here.
    @Test(.timeLimit(.minutes(1))) func wideTablesAreSortedAtOnce() {
        let tables = 0..<10, columns = 0..<2_000
        let now = Compared.snapshot(
            .sqlserver, tables.map { table in Compared.table("T\(table)", columns.map { Compared.column("Column\($0)") }) },
            collation: "Latin1_General_CI_AS"
        )
        let entries = tables.flatMap { table in columns.map { Annotated.entry("x", at: Annotated.place("t\(table)", "column\($0)")) } }
        let (here, gone, unknown) = now.placing(entries)
        #expect(here.count == 20_000 && gone.isEmpty && unknown.isEmpty)
        #expect(here.last?.place == Annotated.place("T9", "Column1999"))
    }

    /// What was not read is not gone.
    @Test func onlyWhatASnapshotCoversCanBeGone() throws {
        let shop = try Annotated(.postgres, [
            Annotated.entry("Orders", at: Annotated.place("orders", in: "archive")), Annotated.entry("Number", at: Annotated.place("orders", "id")),
            Annotated.entry("Bills", at: Annotated.place("invoices")),
        ])
        var now = Compared.snapshot(.postgres, [Compared.table("orders", [], unread: .refused(""))])
        now.limitedTo = ["public"]
        #expect(try shop.annotations.unattached(in: now).map { $0.place } == [Annotated.place("invoices")])
        #expect(try shop.annotations.unattached(in: now).map { $0.candidate } == [nil])
    }

    /// A list of what is gone offers to delete it.
    @Test func aPlaceOfALaterVersionIsKeptAndNotCalledGone() throws {
        let later = [
            Annotated.entry("Next number", at: Annotated.place("orders_id_seq", kind: "sequence")),
            Annotated.entry("At night", at: Annotated.place("orders", "purge", kind: "schedule")),
        ]
        let shop = try Annotated(.postgres, catalog: "shop", later)
        let now = Compared.snapshot(.postgres, [Compared.table("orders", [Compared.column("id")])])
        #expect(try shop.annotations.unattached(in: now).isEmpty)
        let placed = now.placing(later)
        #expect(placed.here.isEmpty && placed.gone.isEmpty && placed.unknown == later)
        // Nor does another database of the connection list them.
        let others = try shop.opened("archive").ofOtherDatabases()
        #expect(others.flatMap { $0.annotations }.isEmpty && others.map { $0.ofLaterKinds } == [2])

        let data = try AnnotationFile.data(of: shop.annotations.all(), engine: .postgres, database: "shop", withAuthors: true).data
        let file = try AnnotationFile.contents(from: data, now: Annotated.later)
        #expect(file.leftOut.count == 0 && Set(file.annotations.map(\.place)) == Set(later.map(\.place)))
        let merge = try Annotated().annotations.merge(file, in: now)
        #expect(merge.added.count == 2 && merge.withoutObject == 0 && merge.addedWithoutObject == 0)
    }
}
