import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("File of names and descriptions")
struct AnnotationFileTests {
    private let everything = AnnotationFacts(
        type: "integer", primaryKey: ["id"], query: "cbf29ce484222325", queryVersion: "8.4", comment: "af63dc4c8601ec8c",
        evidence: "cbf29ce484222325", usedPercent: 52
    )

    private var shop: [SchemaAnnotation] {
        [
            Annotated.entry("Orders", seen: AnnotationFacts(primaryKey: ["id"])),
            Annotated.entry("What was sold.\nOne row for each order.", field: .description, state: .suggested, source: .rule, author: nil),
            Annotated.entry("Total", at: Annotated.place("orders", "total"), date: Annotated.later, seen: everything),
            Annotated.entry("Old orders", at: Annotated.place("orders", in: "archive")),
            Annotated.entry("Large orders", at: Annotated.place("big", in: nil, kind: "view")),
            Annotated.answer("For the audit", to: .indexIdle, at: Annotated.index("orders_note"), seen: everything),
            Annotated.answer(
                "A log.\nNobody updates it.", to: .foreignKeyUnindexed, at: Annotated.constraint(nil, ["shop", "customer"]), state: .dismissed
            ),
        ]
    }

    private func text(_ entries: [SchemaAnnotation], withAuthors: Bool = true) throws -> String {
        let file = try AnnotationFile.data(of: entries, engine: .postgres, database: "shop", withAuthors: withAuthors)
        return String(decoding: file.data, as: UTF8.self)
    }

    private func read(_ text: String, now: Date = Annotated.later) throws -> AnnotationFile.Contents {
        try AnnotationFile.contents(from: Data(text.utf8), now: now)
    }

    private func failure(_ text: String) -> SchemaFile.Failure? {
        do {
            _ = try read(text)
            return nil
        } catch {
            return error as? SchemaFile.Failure
        }
    }

    /// A file with one entry, whose keys are replaced by those of `changes`.
    private func file(_ changes: [String: String?] = [:]) -> String {
        var keys: [String: String] = [
            "schema": #""public""#, "name": #""orders""#, "kind": #""table""#, "field": #""display_name""#, "value": #""Orders""#,
            "state": #""confirmed""#, "source": #""person""#, "changed_at": #""1970-01-12T13:46:40Z""#,
        ]
        for (key, value) in changes { keys[key] = value }
        return file(entries: [keys])
    }

    private func file(entries: [[String: String]]) -> String {
        let names = entries.map { entry in "{" + entry.map { "\"\($0.key)\": \($0.value)" }.joined(separator: ", ") + "}" }
        return #"{"format": "berrydb-names", "format_version": 1, "engine": "postgres", "names": ["# + names.joined(separator: ", ") + "]}"
    }

    @Test func aFileGivesBackWhatWasSaved() throws {
        let contents = try read(text(shop))
        #expect(contents.engine == .postgres && contents.database == "shop" && contents.leftOut.count == 0)
        #expect(contents.changedAt == Annotated.later)
        #expect(contents.annotations.count == shop.count)
        for entry in shop { #expect(contents.annotations.contains(entry), "\(entry.value)") }
    }

    @Test func sameEntriesGiveTheSameFile() throws {
        let first = try text(shop)
        #expect(try text(shop.reversed()) == first)
        #expect(try text(read(first).annotations) == first)
        #expect(first.hasSuffix("}\n"))
        // Part of a second makes no entry later than the one it was made of.
        #expect(try text([Annotated.entry("Orders", date: Annotated.now.addingTimeInterval(0.9))]) == text([Annotated.entry("Orders")]))
    }

    /// The names of the keys, and the words, are part of the format.
    @Test func theFileHasTheDocumentedKeysAndWords() throws {
        let entry = Annotated.entry("Total", at: Annotated.place("orders", "total"), seen: everything)
        #expect(try text([entry]) == """
            {
              "database" : "shop",
              "engine" : "postgres",
              "format" : "berrydb-names",
              "format_version" : 1,
              "names" : [
                {
                  "author" : "An",
                  "changed_at" : "1970-01-12T13:46:40Z",
                  "column" : "total",
                  "field" : "display_name",
                  "kind" : "table",
                  "name" : "orders",
                  "schema" : "public",
                  "seen" : {
                    "comment" : "af63dc4c8601ec8c",
                    "evidence" : "cbf29ce484222325",
                    "primary_key" : [
                      "id"
                    ],
                    "query" : "cbf29ce484222325",
                    "query_version" : "8.4",
                    "type" : "integer",
                    "used_percent" : 52
                  },
                  "source" : "person",
                  "state" : "confirmed",
                  "value" : "Total"
                }
              ]
            }

            """)
        #expect(SchemaAnnotation.Field.description.rawValue == "description" && SchemaAnnotation.State.suggested.rawValue == "suggested")
        #expect(SchemaAnnotation.State.dismissed.rawValue == "dismissed")
        #expect(SchemaAnnotation.Field.finding(.noPrimaryKey).rawValue == "finding_no_primary_key")
        #expect([Annotated.index("a"), Annotated.constraint("a")].map(\.object.kind) == ["index", "constraint"])
        #expect(Annotated.constraint(nil, ["shop", "customer"]).column == "(shop, customer)")
        #expect(SchemaAnnotation.Source.rule.rawValue == "rule" && SchemaAnnotation.Source.assistant.rawValue == "assistant")
        // Of the texts "" and "a": another way to make a mark makes every
        // confirmed name look out of date.
        #expect(AnnotationFacts.mark(ofComment: "") == "cbf29ce484222325" && AnnotationFacts.mark(ofComment: "a") == "af63dc4c8601ec8c")
    }

    @Test func fileNamesNoServer() throws {
        let store = try BerryStore(path: ":memory:")
        let profile = ConnectionProfile(
            driverID: "postgres", name: "Accounting of Ann", host: "ledger.example.net", port: 54_321, username: "reporting", database: "shop"
        )
        try store.save(profile)
        let annotations = SchemaAnnotations(store: store, profileID: profile.id, catalog: "shop", engine: .postgres)
        let query = Compared.view("big", "SELECT secret_column FROM orders", release: "17")
        var column = TableRules.Column(name: "total")
        column.comment = "Checked by the auditors"
        let orders = Compared.table("orders", [Compared.column("total")], rules: TableRules(columns: [column]))
        let (big, total) = (SchemaAnnotation.Place(object: query.key), SchemaAnnotation.Place(object: orders.key, column: "total"))
        let seen = [big: AnnotationFacts(query, column: nil, on: .postgres), total: AnnotationFacts(orders, column: "total", on: .postgres)]
        let edits = [Annotated.edit("Large", at: big), Annotated.edit("Total", at: total)]
        #expect(try annotations.confirm(edits, by: nil, seen: seen, at: Annotated.now).isEmpty)

        let whole = try text(annotations.all())
        let place = try #require(try store.schemaAnnotations(profileID: profile.id, catalog: "shop").first?.place)
        let hidden = [
            "Accounting", "ledger", "example.net", "54321", "reporting", profile.id.uuidString, place, "secret_column", "auditors", "host", "path",
        ]
        for word in hidden { #expect(!whole.localizedCaseInsensitiveContains(word), "\(word)") }
        #expect(whole.contains(#""query" :"#) && whole.contains(#""comment" :"#))
        let document = try JSONDecoder().decode([String: JSONValue].self, from: Data(whole.utf8))
        #expect(Set(document.keys) == ["database", "engine", "format", "format_version", "names"])
        guard case .array(let names)? = document["names"] else { Issue.record("no entries"); return }
        let known: Set = ["changed_at", "column", "field", "kind", "name", "schema", "seen", "source", "state", "value"]
        #expect(names.count == 2 && names.allSatisfy { Set($0.object?.keys.map { $0 } ?? []).isSubset(of: known) })
    }

    @Test func passwordInADescriptionIsMasked() throws {
        let entries = [
            Annotated.entry("Import with postgres://app:hunter2@db1/shop", field: .description), Annotated.entry("Orders"),
            Annotated.entry("Bills", at: Annotated.place("invoices"), more: #"{"links":["postgres://app:hunter2@db1/shop"]}"#),
        ]
        let file = try AnnotationFile.data(of: entries, engine: .postgres, database: nil, withAuthors: true)
        #expect(file.masked == 2)
        #expect(try AnnotationFile.data(of: Array(entries[1...]), engine: .postgres, database: nil, withAuthors: false).masked == 0)
        let whole = String(decoding: file.data, as: UTF8.self)
        #expect(!whole.contains("hunter2") && whole.contains("Import with"))
    }

    /// What would be left out when the file is opened is named at once.
    @Test func whatCannotBeReadAgainIsNotWritten() throws {
        let entries = [
            Annotated.entry("Orders"), Annotated.entry("Odd", at: Annotated.place("a\nb")),
            Annotated.entry("Long", at: Annotated.place(String(repeating: "x", count: 1_001))),
        ]
        let file = try AnnotationFile.data(of: entries, engine: .postgres, database: nil, withAuthors: true)
        #expect(file.leftOut.count == 2 && file.leftOut.names.first == "public.ab: display_name")
        let contents = try AnnotationFile.contents(from: file.data)
        #expect(contents.annotations.map(\.value) == ["Orders"] && contents.leftOut.count == 0)
    }

    @Test func authorsCanBeLeftOut() throws {
        let entry = Annotated.entry("Orders", author: "Ann Example", more: #"{"reviewed_by":"Binh Example"}"#)
        #expect(try text([entry]).contains("Ann Example") && text([entry]).contains("Binh Example"))
        let whole = try text([entry], withAuthors: false)
        #expect(!whole.contains("Example") && !whole.contains("author") && !whole.contains("reviewed_by"))
        #expect(try read(whole).annotations == [Annotated.entry("Orders", author: nil)])
    }

    /// Through the store of another Mac as well.
    @Test func answersGoRoundWithoutAChange() throws {
        let first = try text(shop), other = try Annotated()
        let merge = try other.annotations.merge(read(first))
        #expect(try merge.leftOut.count == 0 && other.annotations.apply(merge) == shop.count)
        #expect(try text(other.annotations.all()) == first)
        #expect(try other.annotations.merge(read(first)).unchanged == shop.count)
    }

    @Test func dismissedOfARuleIsASuggestion() throws {
        let field = #""finding_no_primary_key""#
        for source in ["rule", "assistant", "team"] {
            let entries = try read(file(["field": field, "state": #""dismissed""#, "source": "\"\(source)\""])).annotations
            #expect(entries.map(\.state) == [.suggested], "\(source)")
        }
        #expect(try read(file(["field": field, "state": #""dismissed""#])).annotations.map(\.state) == [.dismissed])
        // Nor is a name dismissed.
        #expect(try read(file(["state": #""dismissed""#])).annotations.map(\.state) == [.suggested])
    }

    @Test func aDecisionAboutARelationshipGoesRound() throws {
        let column = Annotated.place("orders", "customer_id")
        let odd = RelationshipTarget(table: TableRef(name: "my password"), columns: ["user id"])
        let entries = [
            Annotated.entry("crm.customers (id)", at: column, field: .refersTo, seen: AnnotationFacts(type: "integer")),
            Annotated.entry("crm.people (id)\n\(odd)", at: column, field: .refersNotTo, state: .dismissed),
        ]
        let contents = try read(text(entries))
        #expect(contents.leftOut.count == 0 && contents.annotations.count == 2)
        for entry in entries { #expect(contents.annotations.contains(entry), "\(entry.value)") }
        // Each field has one state, and one target has one line.
        func state(_ field: String, _ state: String) throws -> [SchemaAnnotation.State] {
            try read(file(["field": "\"\(field)\"", "state": "\"\(state)\""])).annotations.map(\.state)
        }
        #expect(try state("refers_to", "dismissed") == [.suggested] && state("refers_not_to", "confirmed") == [.suggested])
        #expect(try read(file(["field": #""refers_to""#, "value": #""a (b)\nc (d)""#])).leftOut.count == 1)
    }

    // MARK: Later versions

    /// What a person dismissed stays dismissed in a version that does not know
    /// the field, so that its file changes nothing in the one that does.
    @Test func anOlderAppKeepsTheEntry() throws {
        let field = SchemaAnnotation.Field(rawValue: "colour"), place = Annotated.place("orders", "status")
        let entry = Annotated.entry("Not green", at: place, field: field, state: .dismissed)
        let first = try text([entry]), shop = try Annotated()
        #expect(try read(first).annotations == [entry])
        #expect(try shop.annotations.apply(shop.annotations.merge(read(first))) == 1)
        #expect(try shop.annotations.all() == [entry])
        #expect(try text(shop.annotations.all()) == first)
        // Only a person dismisses, there too.
        for source in ["rule", "assistant", "team"] {
            let entries = try read(file(["field": #""colour""#, "state": #""dismissed""#, "source": "\"\(source)\""])).annotations
            #expect(entries.map(\.state) == [.suggested], "\(source)")
        }
    }

    /// The targets are asked about again instead of being gone.
    @Test func aListThatIsASuggestionIsKept() throws {
        let column = Annotated.place("orders", "customer_id"), target = RelationshipTarget(table: TableRef(name: "people"), columns: ["id"])
        let confirmed = Annotated.entry("customers (id)", at: column, field: .refersTo)
        let rejected = Annotated.entry(target.description, at: column, field: .refersNotTo, state: .suggested)
        let shop = try Annotated()
        #expect(try shop.annotations.apply(shop.annotations.merge(read(text([confirmed, rejected])))) == 2)
        let entries = try shop.annotations.all()
        #expect(entries.contains(confirmed) && entries.contains(rejected))
        let decisions = RelationshipDecisions(entries, engine: .postgres, collation: nil)
        #expect(!decisions.isRejected(target, for: ["customer_id"], in: TableRef(database: "public", name: "orders")))
        let now = Compared.snapshot(.postgres, [Compared.table("orders", [Compared.column("customer_id")])])
        #expect(Set(decisions.unsettled(in: now).map { $0.problem }) == [.inDoubt, .noTarget])

        // Its file changes no decision that is here.
        let mine = Annotated.entry(target.description, at: column, field: .refersNotTo, state: .dismissed)
        #expect(try Annotated(.postgres, [mine]).annotations.merge(read(text([rejected]))).unchanged == 1)
    }

    /// A version that does not know the state of an answer reads, stores and
    /// writes its words as they came.
    @Test func answerFromTheVersionBeforeIsKept() throws {
        let later = try text([
            Annotated.answer("Asked twice", to: .init(rawValue: "of_a_later_version"), at: Annotated.index("a"), state: .init(rawValue: "asked")),
        ])
        let shop = try Annotated(.postgres, [Annotated.answer("Here", to: .indexIdle, at: Annotated.index("a"))])
        #expect(try shop.annotations.apply(shop.annotations.merge(read(later))) == 1)
        let kept = try #require(try shop.annotations.all().first { $0.value == "Asked twice" })
        #expect(kept.field.isFinding && kept.state.rawValue == "asked")
        #expect(try text([kept]) == later)
        // Another text for it changes nothing.
        let other = Annotated.entry("Other", at: kept.place, field: kept.field, date: Annotated.later)
        #expect(try shop.annotations.merge(Annotated.file([other])).unchanged == 1)
    }

    /// A person confirms it like any other, and it goes from one store through
    /// a file to another.
    @Test func anEntryOfALaterKindIsKept() throws {
        let amber = Annotated.place("amber", in: nil, kind: "colour"), field = SchemaAnnotation.Field(rawValue: "colour")
        let places = [amber, Annotated.place("amber", "pale", in: nil, kind: "colour")]
        let shop = try Annotated(.postgres, catalog: "shop")
        let edits = places.flatMap { [Annotated.edit("Warm", at: $0, field: field), Annotated.edit("Amber", at: $0)] }
        #expect(try shop.annotations.confirm(edits, by: "Binh", seen: [:], at: Annotated.later).isEmpty)
        let saved = try shop.annotations.all()
        #expect(saved.count == 4)
        for place in places {
            #expect(saved.contains(Annotated.entry("Warm", at: place, field: field, author: "Binh", date: Annotated.later)))
        }

        let first = try text(saved)
        let file = try read(first)
        #expect(file.leftOut.count == 0 && file.annotations == saved)
        // The schema that it is looked up in has nothing of its kind.
        let now = Compared.snapshot(.postgres, [Compared.table("amber", [Compared.column("id")])])
        let other = try Annotated(.postgres, catalog: "shop")
        #expect(try other.annotations.apply(other.annotations.merge(file, in: now)) == 4)
        #expect(try other.annotations.all() == saved)
        #expect(try text(other.annotations.all()) == first)
        let again = try other.annotations.merge(file, in: now)
        #expect(again.unchanged == 4 && again.saves == 0 && again.conflicts.isEmpty)
    }

    @Test func unknownKeysSurviveImportAndExport() throws {
        let later = file([
            "reviewed_by": #""Binh""#, "weight": "0.1", "links": #"[{"url": "a/b", "n": 12345678901234567890}, null, true]"#,
            "field": #""meaning""#, "state": #""rejected""#, "source": #""team""#, "kind": #""sequence""#,
            "seen": #"{"type": "integer", "unit": {"name": "cent"}, "comment": "sha256:abc"}"#,
        ])
        let shop = try Annotated()
        let contents = try read(later)
        #expect(contents.leftOut.count == 0)
        #expect(try shop.annotations.apply(shop.annotations.merge(contents)) == 1)

        let entry = try #require(try shop.annotations.all().first)
        #expect(entry == contents.annotations.first)
        #expect(entry.field.rawValue == "meaning" && entry.state.rawValue == "rejected" && entry.source.rawValue == "team")
        // A mark in another form is not known, which is not a change.
        #expect(entry.seen == AnnotationFacts(type: "integer"))

        func names(_ text: String) throws -> JSONValue? { try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8))["names"] }
        let saved = try text(shop.annotations.all())
        #expect(try names(saved) == names(later))
        #expect(saved.contains(#""weight" : 0.1"#) && saved.contains("12345678901234567890"))
    }

    /// Another form is not known, and is kept as it came.
    @Test func aShareIsAWholeNumberUpToAHundred() {
        for (value, percent) in [("0", 0), ("52", 52), ("100", 100), ("101", nil), ("-1", nil), ("52.5", nil), ("\"52\"", nil)] as [(String, Int?)] {
            let read = AnnotationFacts.read(JSONValue.object(in: "{\"used_percent\":\(value)}"))
            #expect(read.facts?.usedPercent == percent && read.others.isEmpty == (percent != nil), "\(value)")
        }
    }

    /// A version that does not know a fact keeps it with the keys it does not
    /// know, and this one can open the same store.
    @Test func aFactThatAnEarlierVersionKeptIsKnown() throws {
        let shop = try Annotated(.postgres, [Annotated.answer("A log", to: .noPrimaryKey, at: Annotated.place())])
        try shop.store.changeSchemaAnnotations(profileID: shop.profile, catalog: nil) {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Void) in
            var record = entries[0]
            record.seenJSON = #"{"type":"integer"}"#
            record.moreJSON = #"{"seen":{"evidence":"cbf29ce484222325","unit":"cent"}}"#
            return (save: [record], delete: [], result: ())
        }
        let entry = try #require(try shop.annotations.all().first)
        #expect(entry.seen == AnnotationFacts(type: "integer", evidence: "cbf29ce484222325"))
        #expect(entry.more == #"{"seen":{"unit":"cent"}}"#)
    }

    /// The version that knows a fact writes it with the others, and this one
    /// can open the same store.
    @Test func factsOfALaterVersionInTheStoreAreKept() throws {
        let shop = try Annotated(.postgres, [Annotated.entry("Orders")])
        try shop.store.changeSchemaAnnotations(profileID: shop.profile, catalog: nil) {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Void) in
            var record = entries[0]
            record.seenJSON = #"{"primary_key":["id"],"unit":"cent"}"#
            return (save: [record], delete: [], result: ())
        }
        let entry = try #require(try shop.annotations.all().first)
        #expect(entry.seen == AnnotationFacts(primaryKey: ["id"]) && entry.more == #"{"seen":{"unit":"cent"}}"#)
        #expect(try text([entry]).contains(#""unit" : "cent""#))
        #expect(try shop.annotations.follow([.renameColumn(TableRef(database: "public", name: "orders"), from: "id", to: "number")]).isEmpty)
        #expect(try shop.annotations.all().first?.seen?.primaryKey == ["number"])
        #expect(try shop.annotations.all().first?.more == entry.more)
    }

    @Test func aSectionOfALaterVersionIsNamed() throws {
        let later = file().replacingOccurrences(of: #""engine""#, with: #""relationships": [1], "engine""#)
        #expect(try read(later).leftOut.names == ["relationships"])
        #expect(try read(later).annotations.count == 1)
    }

    // MARK: Files that do not fit

    @Test func whatCannotBeReadSaysWhy() throws {
        let whole = try text(shop)
        #expect(failure(whole) == nil)
        #expect(failure(String(whole.prefix(whole.count / 2))) == .damaged)
        #expect(failure(whole.replacingOccurrences(of: #""engine" : "postgres""#, with: #""engine" : "abacus""#)) == .unknownEngine("abacus"))
        #expect(failure(whole.replacingOccurrences(of: #""names""#, with: #""titles""#)) == .damaged)
        #expect(failure(whole.replacingOccurrences(of: #""format_version" : 1"#, with: #""format_version" : 2"#)) == .newerVersion(2))
        let schema = Compared.snapshot(.postgres, [Compared.table("t", [Compared.column("id")])])
        let schemaFile = String(decoding: try SchemaFile.data(of: schema), as: UTF8.self)
        #expect(failure(schemaFile) == .notSchemaFile)
        for other in ["", "[]", #"{"names": []}"#] { #expect(failure(other) == .notSchemaFile, "\(other)") }
        #expect(throws: SchemaFile.Failure.tooLarge) { try AnnotationFile.contents(from: Data(count: SchemaFile.largest + 1)) }
    }

    /// The others of the file are still read.
    @Test(arguments: [
        ["value": nil], ["value": "7"], ["value": #"" ""#], ["value": #""a\nb""#], ["name": #""a\u0000b""#], ["name": #""""#],
        ["changed_at": #""yesterday""#], ["changed_at": #""1969-12-31T23:59:59Z""#],
        ["changed_at": "0"], ["state": #""Con firmed""#], ["seen": #""all""#], ["weight": "1e400"], ["column": "3"],
    ] as [[String: String?]])
    func anEntryThatCannotBeUsedIsNamed(_ change: [String: String?]) throws {
        let broken = file(change), whole = file(["name": #""invoices""#])
        let entry = try #require(broken.range(of: "[")).upperBound..<broken.index(broken.endIndex, offsetBy: -2)
        let both = whole.replacingOccurrences(of: #""names": ["#, with: #""names": ["# + broken[entry] + ", ")
        let contents = try read(both)
        #expect(contents.annotations.map(\.place) == [Annotated.place("invoices")])
        #expect(contents.leftOut.count == 1, "\(contents.leftOut)")
    }

    @Test func whatIsLeftOutHasItsName() throws {
        let long = file(["column": #""total""#, "value": "\"\(String(repeating: "x", count: 201))\""])
        #expect(try read(long).leftOut.names == ["public.orders.total: display_name"])
        #expect(try read(file(["name": nil])).leftOut.names == ["names[0]"])
        let turned = file(["name": #""a\u202E\nb""#])
        #expect(try read(turned).leftOut.names == ["public.ab: display_name"])
    }

    @Test func twoTextsForOnePlaceAreBothLeftOut() throws {
        let entries = try [Annotated.entry("Orders"), Annotated.entry("Sales"), Annotated.entry("Bills", at: Annotated.place("invoices"))]
        let contents = try read(text(entries))
        #expect(contents.annotations.map(\.value) == ["Bills"] && contents.leftOut.names == ["public.orders: display_name"])
    }

    /// On the small stack of a background task, and from the store as well.
    @Test func aFileNestedTooDeepIsRefused() async throws {
        // The file, its list and the entry are three levels.
        func nested(_ levels: Int) -> String {
            file(["links": String(repeating: "[", count: levels - 3) + String(repeating: "]", count: levels - 3)])
        }
        let deepest = nested(32), refused = [nested(33), nested(400)]
        let results = await Task.detached { [self] in
            (deepest: Result { try read(deepest).annotations.first }, failures: refused.map { failure($0) })
        }.value
        #expect(results.failures == [.damaged, .damaged])
        let entry = try #require(try results.deepest.get())

        let shop = try Annotated(.postgres, [entry])
        #expect(try shop.annotations.all() == [entry])
        #expect(try read(text([entry])).annotations == [entry])
        try shop.store.changeSchemaAnnotations(profileID: shop.profile, catalog: nil) {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Void) in
            var record = entries[0]
            record.moreJSON = #"{"links":\#(String(repeating: "[", count: 200))\#(String(repeating: "]", count: 200))}"#
            return (save: [record], delete: [], result: ())
        }
        let annotations = shop.annotations
        #expect(try await Task.detached { try annotations.all().map(\.more) }.value == [nil])
    }

    @Test func aFileWithTooManyValuesIsRefused() throws {
        // The file, its three other keys, the list, the entry and its values.
        let data = Data(file(["links": "[0, 0, 0]"]).utf8)
        #expect(AnnotationFile.refusal(of: data, mostValues: 18) == nil && AnnotationFile.refusal(of: data, mostValues: 17) == .tooLarge)
        #expect(AnnotationFile.refusal(of: data) == nil)
    }

    /// Entries with every key, and three columns in the primary key.
    @Test func aHundredThousandFullEntriesFit() throws {
        let seen = AnnotationFacts(type: "integer", primaryKey: ["a", "b", "c"], query: "cbf29ce484222325", queryVersion: "16", comment: "af63dc4c8601ec8c")
        let entries = (0..<2).map { Annotated.entry("Total", at: Annotated.place("orders", "c\($0)"), seen: seen) }
        func values(_ entries: [SchemaAnnotation]) throws -> Int {
            let data = try AnnotationFile.data(of: entries, engine: .postgres, database: "shop", withAuthors: true).data
            return try #require(JSONText.extent(of: data)).values
        }
        let one = try values(entries) - values([entries[0]])
        #expect(one * 100_000 <= AnnotationFile.mostValues * 3 / 5)
    }

    @Test func onlyTheFirstOnesAreNamed() throws {
        let contents = try read(file(entries: Array(repeating: ["name": "7"], count: 250)))
        #expect(contents.leftOut.count == 250 && contents.leftOut.names.count == 100 && contents.leftOut.names.last == "names[99]")
        var more = contents.leftOut
        more.add(["orders"])
        #expect(more.count == 251 && more.names == contents.leftOut.names)
    }

    @Test func charactersThatNobodySeesAreTakenOut() throws {
        let contents = try read(file(["value": #""Or\u202Eders\u0007""#, "author": #"" \u2066An""#]))
        #expect(contents.annotations.map(\.value) == ["Orders"] && contents.annotations.first?.author == "An")
    }

    @Test func aDateAheadOfNowIsNow() throws {
        let ahead = file(["changed_at": #""2999-01-01T00:00:00Z""#])
        #expect(try read(ahead).annotations.first?.changedAt == Annotated.later)
        // The store cannot read a year of five digits again.
        let far = try read(file(["changed_at": #""12026-12-28T00:00:00Z""#]))
        #expect(far.annotations.allSatisfy { $0.changedAt <= Annotated.later } && far.annotations.count + far.leftOut.count == 1)
    }
}
