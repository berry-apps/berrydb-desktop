import BerryDiagram
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("What people said about relationships")
struct RelationshipDecisionsTests {
    private typealias Target = RelationshipTarget
    private typealias Engine = SchemaSnapshot.Engine

    private static let orders = TableRef(database: "public", name: "orders")
    private static let customers = target("customers"), people = target("people")
    private static let column = Annotated.place("orders", "customer_id")

    private static func target(_ table: String, _ columns: [String] = ["id"], in schema: String? = "public") -> Target {
        Target(table: TableRef(database: schema, name: table), columns: columns)
    }

    private static func confirmed(_ target: Target, at place: Annotated.Place = column, seen: AnnotationFacts? = nil) -> SchemaAnnotation {
        Annotated.entry(target.description, at: place, field: .refersTo, seen: seen)
    }

    private static func rejected(_ targets: [Target], at place: Annotated.Place = column, seen: AnnotationFacts? = nil) -> SchemaAnnotation {
        let value = targets.map(\.description).sorted().joined(separator: "\n")
        return Annotated.entry(value, at: place, field: .refersNotTo, state: .dismissed, seen: seen)
    }

    private static func decisions(_ entries: [SchemaAnnotation], on engine: Engine = .postgres) -> RelationshipDecisions {
        RelationshipDecisions(entries, engine: engine, collation: nil)
    }

    /// As a screen does it that has read the entries.
    private static func edits(
        _ decision: RelationshipDecisions.Decision, _ target: Target, in shop: Annotated
    ) throws -> [SchemaAnnotations.Edit] {
        try decisions(shop.annotations.all()).edits(decision, target, for: ["customer_id"], in: column.object)
    }

    private static func save(_ edits: [SchemaAnnotations.Edit], in shop: Annotated) throws -> [AnnotationMerge.Conflict] {
        try shop.annotations.confirm(edits, by: "An", seen: [column: AnnotationFacts(type: "integer")], at: Annotated.later)
    }

    private static func decide(_ decision: RelationshipDecisions.Decision, _ target: Target, in shop: Annotated) throws {
        let conflicts = try save(edits(decision, target, in: shop), in: shop)
        #expect(conflicts.isEmpty)
    }

    private static func values(_ shop: Annotated) throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try shop.annotations.all().map { ($0.field.rawValue, $0.value) })
    }

    /// Has every table that the tests reject or confirm.
    private static var shopNow: SchemaSnapshot {
        let tables = ["customers", "people", "sellers", "staff"].map { table($0) }
        return Compared.snapshot(.postgres, tables + [table("orders", ["customer_id"])])
    }

    private static func table(_ name: String, _ columns: [String] = [], rules: TableRules? = TableRules()) -> SchemaSnapshot.Object {
        Compared.table(name, [Compared.column("id", key: true)] + columns.map { Compared.column($0) }, rules: rules)
    }

    // MARK: The text of a target

    @Test func aTargetIsWrittenAsPeopleReadIt() {
        #expect(Self.target("customers", in: "crm").description == "crm.customers (id)")
        #expect(Self.target("orders", ["shop", "no"], in: nil).description == "orders (shop, no)")
        #expect(Self.target("Order Details", ["Order ID"], in: "dbo").description == "dbo.Order Details (Order ID)")
        #expect(Self.target("a.b", ["é"], in: nil).description == #"a\u{2e}b (é)"#)
    }

    @Test func aTargetReadsBackWithOddNames() throws {
        let odd = [
            "a.b", "a b", " a", "a ", "a  b", "a (b)", "a, b", #"a"b"#, "a'b", "a`b", #"a\b"#, #"\u{2e}"#, "a\nb", "a\r\nb", "a\tb", "[a]", "{a}",
            "\u{202E}a", "a\u{2028}b", "\u{301}a", "e\u{301}", "\u{E9}", "a--b", "-a", "0x1F", "password 0x1F", "$$", "$a$", "a$b",
            "password", "my password", "identified by", "pwd=x",
            "password\u{FF1D}x", "https://u:p@h", "🍓", "a#", "/*a*/",
        ]
        for name in odd {
            for target in [Self.target(name, [name, "id"], in: name), Self.target(name, [name], in: nil)] {
                let text = target.description
                let read = try #require(Target(text), "\(text)")
                // By the characters: `==` takes two forms of a letter for one.
                #expect([read.table.database, read.table.name].map { $0?.spelledOut } == [target.table.database, name].map { $0?.spelledOut })
                #expect(read.columns.map(\.spelledOut) == target.columns.map(\.spelledOut))
                // Neither the store nor a file changes it.
                #expect(try AnnotationText.checked(text, as: .refersTo) == text && AnnotationFacts.withoutPasswords(text) == text, "\(text)")
            }
        }
    }

    @Test(arguments: [
        "", "a", "a(b)", "a (b", "a (b) ", "a (b))", "a ()", "a (b,c)", "a (b, )", ".a (b)", "a.b.c (d)", " (b)", "a.b (c).d", "a (b, c.d)",
        #"a\u{zz} (b)"#, #"a\u{110000} (b)"#, #"a\ (b)"#,
    ])
    func anotherTextIsNoTarget(text: String) {
        #expect(Target(text) == nil)
    }

    // MARK: Deciding

    @Test func rejectingOneTargetKeepsAnother() throws {
        let shop = try Annotated()
        try Self.decide(.reject, Self.people, in: shop)
        let one = Self.decisions(try shop.annotations.all())
        #expect(one.isRejected(Self.people, for: ["customer_id"], in: Self.orders))
        #expect(!one.isRejected(Self.customers, for: ["customer_id"], in: Self.orders))
        #expect(!one.isRejected(Self.people, for: ["seller_id"], in: Self.orders))

        try Self.decide(.reject, Self.customers, in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": "public.customers (id)\npublic.people (id)"])
        let entry = try #require(try shop.annotations.all().first)
        #expect(entry.state == .dismissed && entry.seen == AnnotationFacts(type: "integer"))
        try Self.decide(.takeBack, Self.customers, in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": "public.people (id)"])
        try Self.decide(.takeBack, Self.people, in: shop)
        #expect(try shop.annotations.all().isEmpty)
    }

    @Test func confirmingOneTargetKeepsTheRejectionOfAnother() throws {
        let shop = try Annotated(.postgres, [Self.rejected([Self.customers, Self.people])])
        try Self.decide(.confirm, Self.customers, in: shop)
        #expect(try Self.values(shop) == ["refers_to": "public.customers (id)", "refers_not_to": "public.people (id)"])
        let decisions = Self.decisions(try shop.annotations.all())
        #expect(decisions.target(of: ["customer_id"], in: Self.orders) == Self.customers)
        #expect(decisions.isRejected(Self.people, for: ["customer_id"], in: Self.orders))

        // And the other way round.
        try Self.decide(.reject, Self.customers, in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": "public.customers (id)\npublic.people (id)"])
    }

    /// Who confirmed it stays who confirmed it.
    @Test func rejectingAnotherTargetLeavesTheConfirmedOneAlone() throws {
        let confirmed = Self.confirmed(Self.customers), shop = try Annotated(.postgres, [confirmed])
        try Self.decide(.reject, Self.people, in: shop)
        #expect(try shop.annotations.all().contains(confirmed))
        #expect(try Self.values(shop)["refers_not_to"] == "public.people (id)")
    }

    /// Nothing of the other window is overwritten, and what contradicts it does
    /// not count on either side.
    @Test func aDecisionOfAnotherWindowIsNotOverwritten() throws {
        let shop = try Annotated()
        let confirming = try Self.edits(.confirm, Self.customers, in: shop), other = try Self.edits(.reject, Self.people, in: shop)
        try Self.decide(.reject, Self.customers, in: shop)

        let conflicts = try Self.save(confirming, in: shop)
        #expect(conflicts.map(\.mine?.value) == ["public.customers (id)"] && conflicts.map(\.theirs.field) == [.refersNotTo])
        #expect(try Self.values(shop) == ["refers_to": "public.customers (id)", "refers_not_to": "public.customers (id)"])
        #expect(try Self.save(other, in: shop).map(\.mine?.field) == [.refersTo, .refersNotTo])

        let decisions = Self.decisions(try shop.annotations.all())
        #expect(decisions.target(of: ["customer_id"], in: Self.orders) == nil)
        #expect(!decisions.isRejected(Self.customers, for: ["customer_id"], in: Self.orders))
        let now = Compared.snapshot(.postgres, [Self.table("customers"), Self.table("orders", ["customer_id"])])
        #expect(decisions.relationships(in: now).isEmpty && decisions.unsettled(in: now).map { $0.problem } == [.contradicted])

        try Self.decide(.confirm, Self.customers, in: shop)
        #expect(try Self.values(shop) == ["refers_to": "public.customers (id)"])
    }

    /// Two windows that say different things about one column agree when they
    /// are about different targets.
    @Test func aDecisionAboutAnotherTargetIsNoConflict() throws {
        let shop = try Annotated(), none = Self.decisions([])
        let rejecting = try Self.edits(.reject, Self.people, in: shop), confirming = try Self.edits(.confirm, Self.customers, in: shop)
        #expect(try Self.save(confirming, in: shop).isEmpty)
        let conflicts = try Self.save(rejecting, in: shop)
        #expect(conflicts.map(\.theirs.field) == [.refersTo] && none.conflicts(conflicts, about: Self.people).isEmpty)
        #expect(none.conflicts(conflicts, about: Self.customers).count == 1)
        #expect(try Self.values(shop) == ["refers_to": Self.customers.description, "refers_not_to": Self.people.description])
        // The list of now was not seen, so nothing of this was saved.
        let late = try Self.save(none.edits(.reject, Self.target("sellers"), for: ["customer_id"], in: Self.column.object), in: shop)
        #expect(none.conflicts(late, about: Self.target("sellers")).map(\.theirs.field) == [.refersNotTo])
    }

    @Test func aLineOfALaterVersionStays() throws {
        let later = Annotated.entry("anything * else\npublic.people (id)", at: Self.column, field: .refersNotTo, state: .dismissed)
        let shop = try Annotated(.postgres, [later])
        try Self.decide(.reject, Self.customers, in: shop)
        try Self.decide(.takeBack, Self.people, in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": "anything * else\npublic.customers (id)"])
    }

    @Test func eachFieldHasItsOwnState() throws {
        let shop = try Annotated()
        let wrong: [(SchemaAnnotation.Field, SchemaAnnotation.State)] = [
            (.refersTo, .dismissed), (.refersNotTo, .confirmed), (.refersTo, .suggested),
        ]
        for (field, state) in wrong {
            #expect(throws: SchemaAnnotations.Refusal.otherState) {
                _ = try shop.annotations.confirm(
                    [Annotated.edit("a (b)", at: Self.column, field: field, state: state)], by: nil, seen: [:], at: Annotated.now
                )
            }
        }
    }

    @Test func aSuggestionDecidesNothing() {
        let entries = [
            Annotated.entry("public.customers (id)", at: Self.column, field: .refersTo, state: .suggested, source: .rule),
            Annotated.entry("public.people (id)", at: Self.column, field: .refersNotTo, state: .suggested, source: .assistant),
        ]
        let decisions = Self.decisions(entries)
        #expect(decisions.target(of: ["customer_id"], in: Self.orders) == nil)
        #expect(!decisions.isRejected(Self.people, for: ["customer_id"], in: Self.orders))
        let now = Compared.snapshot(.postgres, [Self.table("customers"), Self.table("orders", ["customer_id"])])
        #expect(decisions.relationships(in: now).isEmpty && decisions.unsettled(in: now).isEmpty)
    }

    /// MySQL takes two cases of a column for one, and not those of a table.
    @Test func namesAreComparedAsTheServerDoes() {
        let place = Annotated.place("orders", "customer_id", in: "shop"), table = TableRef(database: "shop", name: "orders")
        let decisions = Self.decisions([Self.rejected([Self.target("people", in: "shop")], at: place)], on: .mysql)
        #expect(decisions.isRejected(Self.target("people", ["ID"], in: "shop"), for: ["Customer_ID"], in: table))
        #expect(!decisions.isRejected(Self.target("People", in: "shop"), for: ["customer_id"], in: table))
    }

    // MARK: Findings

    private static func likely(_ entries: [SchemaAnnotation]) throws -> (open: [Finding], decided: Int) {
        let snapshot = Compared.snapshot(.postgres, [
            table("customers"), table("sellers"), table("people"), table("orders", ["customer_id", "seller_id"]),
        ])
        let found = try CatalogChecks.run(on: snapshot, dialect: nil, checks: [.likelyRelationship]).found
        return CatalogChecks.withoutDecided(found, decisions(entries), in: snapshot)
    }

    @Test func aDecidedPairIsNoFinding() throws {
        let all = try Self.likely([])
        #expect(all.open.map(\.place.column) == ["customer_id", "seller_id"] && all.decided == 0)
        for entry in [Self.confirmed(Self.customers), Self.rejected([Self.customers])] {
            let rest = try Self.likely([entry])
            #expect(rest.open.map(\.place.column) == ["seller_id"] && rest.decided == 1)
        }
        #expect(try Self.likely([Self.rejected([Self.people])]).open.count == 2)
        // Not decided, so it is asked again.
        #expect(try Self.likely([Self.confirmed(Self.customers), Self.rejected([Self.customers])]).open.count == 2)
    }

    @Test func aConfirmedTargetHidesOtherGuesses() throws {
        let rest = try Self.likely([Self.confirmed(Self.people)])
        #expect(rest.open.map(\.place.column) == ["seller_id"] && rest.decided == 1)
    }

    /// `customers` can be what the table is called now.
    @Test func aConfirmedTargetThatIsGoneHidesNoGuess() throws {
        let rest = try Self.likely([Self.confirmed(Self.target("clients"))])
        #expect(rest.open.map(\.place.column) == ["customer_id", "seller_id"] && rest.decided == 0)
    }

    // MARK: In a schema

    @Test func aConfirmedOneHasTheIDOfTheGuess() throws {
        let snapshot = Compared.snapshot(.postgres, [Self.table("customers"), Self.table("orders", ["customer_id"])])
        let guesses = try LikelyRelationships.find(in: GraphReader.StoredDiagram(of: snapshot).model)
        let confirmed = Self.decisions([Self.confirmed(Self.customers)]).relationships(in: snapshot)
        #expect(guesses.count == 1 && confirmed.map(\.id) == guesses.map(\.id) && confirmed.map(\.constraint) == guesses.map(\.constraint))
        #expect(confirmed.map(\.child) == guesses.map(\.child) && confirmed.map(\.parent) == guesses.map(\.parent))
        #expect(confirmed.map(\.isConfirmed) == [true])
    }

    /// Each decision that counts is there once, with who made it.
    @Test func allThatCountsIsListed() throws {
        let confirmed = Self.confirmed(Self.customers), rejected = Self.rejected([Self.people, Self.target("staff")])
        let decisions = Self.decisions([confirmed, rejected]), all = decisions.standing(in: Self.shopNow)
        #expect(all.map(\.isConfirmed) == [true, false, false] && all.map(\.entry) == [confirmed, rejected, rejected])
        #expect(all.map(\.subject.target) == [Self.customers, Self.people, Self.target("staff")])
        #expect(all.compactMap { decisions.standing($0.subject) } == all)
        let open = try #require(RelationshipSubject(all[0].subject.key))
        #expect(open == all[0].subject && open.columns == ["customer_id"])
        #expect(decisions.standing(RelationshipSubject(table: open.table, columns: ["customer_id"], target: Self.target("sellers"))) == nil)

        // Neither of a pair that contradicts itself counts.
        let both = Self.decisions([confirmed, Self.rejected([Self.customers, Self.people])])
        #expect(both.standing(in: Self.shopNow).map(\.subject.target) == [Self.people])
    }

    /// One column refers to one target, so the other one goes with a new
    /// confirmation. It is known before, also when it does not count now.
    @Test func whatAConfirmationReplacesIsKnown() throws {
        let entry = Self.confirmed(Self.customers), table = Annotated.place("orders").object
        let people = RelationshipSubject(table: table, columns: ["customer_id"], target: Self.people)
        let same = RelationshipSubject(table: table, columns: ["customer_id"], target: Self.customers)
        #expect(Self.decisions([entry]).replaced(by: people) == entry && Self.decisions([entry]).replaced(by: same) == nil)
        var doubted = entry
        doubted.state = .suggested
        #expect(Self.decisions([doubted]).replaced(by: people) == doubted)
        #expect(Self.decisions([Self.rejected([Self.customers])]).replaced(by: people) == nil)
    }

    /// A decision is kept with what the column was then, and at a view where the
    /// columns are those of one.
    @Test func aChangeKnowsWhatTheColumnsAre() throws {
        let decisions = Self.decisions([]), subject = RelationshipSubject(table: Self.column.object, columns: ["customer_id"], target: Self.customers)
        let known = decisions.change(.confirm, subject, in: Self.shopNow)
        #expect(Set(known.edits.map(\.place)) == [Self.column] && known.seen == [Self.column: AnnotationFacts(type: "integer")])
        #expect(decisions.change(.confirm, subject, in: nil).seen.isEmpty)
        let view = Compared.view("orders", nil)
        let ofView = decisions.change(.reject, subject, in: Compared.snapshot(.postgres, [view]))
        #expect(Set(ofView.edits.map(\.place.object.kind)) == ["view"])
    }

    /// What to decide again is known, unless a later version wrote it.
    @Test func anUnsettledOneSaysWhatItIsAbout() throws {
        let place = Annotated.constraint(nil, ["shop", "no"], of: "lines")
        let entry = Self.rejected([Self.target("orders", ["shop", "no"])], at: place)
        let one = RelationshipDecisions.Unsettled(entry: entry, target: "public.orders (shop, no)", problem: .inDoubt)
        let subject = try #require(one.subject)
        #expect(subject.table == Annotated.place("lines").object && subject.columns == ["shop", "no"])
        #expect(subject.target == Self.target("orders", ["shop", "no"]))
        #expect(RelationshipDecisions.Unsettled(entry: entry, target: "anything * else", problem: .ofLaterVersion).subject == nil)
    }

    @Test func aDeclaredKeyTakesOver() throws {
        let entry = Self.confirmed(Self.customers)
        func lines(_ keys: [TableRules.ForeignKey]) -> Int {
            let snapshot = Compared.snapshot(.postgres, [
                Self.table("customers"), Self.table("people"), Self.table("orders", ["customer_id"], rules: TableRules(foreignKeys: keys)),
            ])
            let decisions = Self.decisions([entry])
            #expect(decisions.unsettled(in: snapshot).isEmpty)
            #expect(decisions.target(of: ["customer_id"], in: Self.orders) == Self.customers)
            let lines = decisions.relationships(in: snapshot).count
            // It stays a decision, and says that a key has it by now.
            #expect(decisions.standing(in: snapshot).map { $0.isDeclared } == [lines == 0])
            return lines
        }
        #expect(lines([]) == 1)
        #expect(lines([Compared.key(to: "customers")]) == 0)
        #expect(lines([Compared.key("wide", ["id", "customer_id"], to: "customers", ["shop", "id"])]) == 0)
        // It says something else, and so does a key to another column.
        #expect(lines([Compared.key(to: "people")]) == 1)
        #expect(lines([Compared.key(to: "customers", ["number"])]) == 1)
    }

    @Test func aDeclaredKeyContradictsARejection() {
        let keys = TableRules(foreignKeys: [Compared.key(to: "customers")])
        let now = Compared.snapshot(.postgres, [Self.table("customers"), Self.table("people"), Self.table("orders", ["customer_id"], rules: keys)])
        let standing = Self.decisions([Self.rejected([Self.customers, Self.people])]).standing(in: now)
        #expect(standing.filter { $0.isDeclared }.map { $0.subject.target } == [Self.customers] && standing.count == 2)
    }

    /// Such a key refers to the primary key, whose columns are not in it.
    @Test func aKeyWithoutColumnsOfItsParentDeclaresALine() {
        func key(_ referenced: String?, to parent: String = "customers", of child: String = "orders") -> ForeignKeyConstraint {
            ForeignKeyConstraint(
                source: TableRef(name: child), target: TableRef(name: parent), ordinal: 0,
                pairs: [.init(column: "customer_id", referencedColumn: referenced)], isEnforced: nil, isValidated: nil
            )
        }
        let decisions = Self.decisions([], on: .sqlite), line = key("id")
        #expect(decisions.declares(key(nil), line) && decisions.declares(key("ID", to: "Customers"), line))
        #expect(!decisions.declares(key("number"), line) && !decisions.declares(key(nil, to: "people"), line))
        #expect(!decisions.declares(key(nil, of: "bills"), line))
    }

    @Test func aKeyOfSeveralColumns() throws {
        let columns = ["shop", "order_no"], target = Self.target("orders", ["shop", "no"])
        let place = Annotated.constraint(nil, columns, of: "lines")
        let shop = try Annotated()
        let edits = Self.decisions([]).edits(.confirm, target, for: columns, in: Annotated.place("lines").object)
        #expect(edits.map(\.place) == [place, place])
        #expect(try shop.annotations.confirm(edits, by: "An", seen: [:], at: Annotated.now).isEmpty)
        let decisions = Self.decisions(try shop.annotations.all())
        #expect(decisions.target(of: columns, in: TableRef(database: "public", name: "lines")) == target)

        let whole = Compared.snapshot(.postgres, [Self.table("orders", ["shop", "no"]), Self.table("lines", columns)])
        #expect(decisions.relationships(in: whole).map(\.constraint.pairs) == [[
            .init(column: "shop", referencedColumn: "shop"), .init(column: "order_no", referencedColumn: "no"),
        ]])
        #expect(try decisions.unsettled(in: whole).isEmpty && shop.annotations.unattached(in: whole).isEmpty)
        // No list of columns has it when one of them is gone.
        let less = Compared.snapshot(.postgres, [Self.table("orders", ["shop", "no"]), Self.table("lines", ["shop"])])
        #expect(decisions.relationships(in: less).isEmpty && decisions.unsettled(in: less).map { $0.problem } == [.noColumn])
    }

    @Test func aTargetThatIsGoneIsSaid() {
        let decisions = Self.decisions([Self.confirmed(Self.customers)]), orders = Self.table("orders", ["customer_id"])
        let numbered = Compared.table("customers", [Compared.column("number", key: true)])
        for objects in [[orders], [orders, numbered]] {
            let now = Compared.snapshot(.postgres, objects)
            #expect(decisions.relationships(in: now).isEmpty && decisions.unsettled(in: now).map { $0.problem } == [.noTarget])
        }
        // Not read is not gone.
        let unread = Compared.snapshot(.postgres, [orders, Compared.table("customers", [], unread: .noAnswer)])
        #expect(decisions.relationships(in: unread).count == 1 && decisions.unsettled(in: unread).isEmpty)
    }

    /// The table can have got another name in another tool, and the guess about
    /// that one shows as if nobody had answered.
    @Test func aRejectedTargetThatIsGoneIsSaid() {
        let decisions = Self.decisions([Self.rejected([Self.customers, Self.people])])
        let now = Compared.snapshot(.postgres, [Self.table("customer"), Self.table("people"), Self.table("orders", ["customer_id"])])
        let open = decisions.unsettled(in: now)
        #expect(open.map { $0.target } == [Self.customers.description] && open.map { $0.problem } == [.noTarget])
        #expect(open.map { $0.entry.field } == [.refersNotTo])
        #expect(decisions.unsettled(in: Self.shopNow).isEmpty)
    }

    @Test func whatALaterVersionWroteIsSaid() {
        let lines = Annotated.entry("anything * else\npublic.people (id)", at: Self.column, field: .refersNotTo, state: .dismissed)
        let open = Self.decisions([lines]).unsettled(in: Self.shopNow)
        #expect(open.map { $0.target } == ["anything * else"] && open.map { $0.problem } == [.ofLaterVersion])
        let state = Annotated.entry(Self.people.description, at: Self.column, field: .refersNotTo, state: .init(rawValue: "asked"))
        #expect(Self.decisions([state]).unsettled(in: Self.shopNow).map { $0.problem } == [.ofLaterVersion])
    }

    /// The names without a place have it, to give it another column.
    @Test func aDecisionWhoseColumnIsGoneIsListed() throws {
        let entry = Self.confirmed(Self.customers, seen: AnnotationFacts(type: "integer"))
        let shop = try Annotated(.postgres, [entry])
        let now = Compared.snapshot(.postgres, [Self.table("customers"), Compared.table("orders", [Compared.column("customer_no")])])
        let lost = try shop.annotations.unattached(in: now)
        #expect(lost.map { $0.place } == [Self.column] && lost.map { $0.candidate } == [Annotated.place("orders", "customer_no")])
        #expect(try shop.annotations.texts(at: lost.map { $0.place }) == [[entry]])
        #expect(Self.decisions([entry]).unsettled(in: now).isEmpty)
    }

    // MARK: Names that change

    @Test func decisionsFollowARenamedTable() throws {
        let seen = AnnotationFacts(type: "integer")
        let suggested = Annotated.entry(
            Self.customers.description, at: Annotated.place("notes", "about"), field: .refersTo, state: .suggested, source: .rule
        )
        let shop = try Annotated(.postgres, [
            Self.confirmed(Self.customers, seen: seen), Self.rejected([Self.customers, Self.people], at: Annotated.place("orders", "seller_id")),
            Self.confirmed(Self.target("customers", ["shop", "no"]), at: Annotated.constraint(nil, ["a", "b"])), suggested,
        ])
        func table(_ name: String) -> TableRef { TableRef(database: "public", name: name) }
        let inTheWay = try shop.annotations.follow([
            .renameTable(table("orders"), to: "sales"), .renameTable(table("customers"), to: "zclients"),
            .renameColumn(table("zclients"), from: "id", to: "key"), .renameColumn(table("zclients"), from: "no", to: "number"),
            .renameColumn(table("sales"), from: "customer_id", to: "client"), .renameColumn(table("sales"), from: "a", to: "c"),
        ])
        #expect(inTheWay.isEmpty)
        let entries = try shop.annotations.all()
        func entry(_ place: Annotated.Place) -> SchemaAnnotation? { entries.first { $0.place == place } }
        let client = entry(Annotated.place("sales", "client"))
        #expect(entries.count == 4 && client?.value == "public.zclients (key)" && client?.state == .confirmed && client?.seen == seen)
        let seller = entry(Annotated.place("sales", "seller_id"))
        #expect(seller?.value == "public.people (id)\npublic.zclients (key)" && seller?.state == .dismissed)
        #expect(entry(Annotated.constraint(nil, ["c", "b"], of: "sales"))?.value == "public.zclients (shop, number)")
        #expect(entry(Annotated.place("notes", "about"))?.value == "public.zclients (key)")
    }

    @Test func targetsFollowColumnsThatSwapTheirNames() throws {
        let shop = try Annotated(.postgres, [Self.rejected([Self.target("customers", ["a"]), Self.target("customers", ["b", "a"])])])
        let table = TableRef(database: "public", name: "customers")
        #expect(try shop.annotations.follow([.renameColumn(table, from: "a", to: "b"), .renameColumn(table, from: "b", to: "a")]).isEmpty)
        #expect(try shop.values() == ["public.customers (a, b)\npublic.customers (b)"])
    }

    /// The rejection was about a table that is gone, and may not hide the one
    /// that has its name now. The other one is about the same table as before.
    @Test func aTargetWhoseNameIsGivenAgainIsInDoubt() throws {
        let shop = try Annotated(.postgres, [Self.rejected([Self.customers, Self.people], seen: AnnotationFacts(type: "integer"))])
        let renamed = try shop.annotations.follow([.renameTable(TableRef(database: "public", name: "clients"), to: "customers")])
        #expect(renamed == [Self.column])
        let entry = try #require(try shop.annotations.all().first)
        #expect(entry.state == .dismissed && entry.seen == AnnotationFacts(type: "integer"))
        #expect(entry.value == "public.customers (id)?\npublic.people (id)")
        #expect(try AnnotationText.checked(entry.value, as: .refersNotTo) == entry.value)
        #expect(AnnotationFacts.withoutPasswords(entry.value) == entry.value)
        let decisions = Self.decisions([entry])
        #expect(!decisions.isRejected(Self.customers, for: ["customer_id"], in: Self.orders))
        #expect(decisions.isRejected(Self.people, for: ["customer_id"], in: Self.orders))
        let open = decisions.unsettled(in: Self.shopNow)
        #expect(open.map { $0.target } == [Self.customers.description] && open.map { $0.problem } == [.inDoubt])
        // A decision about another target settles nothing about this one.
        let other = Self.target("sellers")
        try Self.decide(.reject, other, in: shop)
        try Self.decide(.takeBack, other, in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": "public.customers (id)?\npublic.people (id)"])

        try Self.decide(.reject, Self.customers, in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": "public.customers (id)\npublic.people (id)"])
        #expect(try Self.decisions(shop.annotations.all()).unsettled(in: Self.shopNow).isEmpty)
    }

    /// `clients` got another name elsewhere, and `customers` gets its name here.
    /// What was said about the first one is still to be settled.
    @Test func aTargetInDoubtStaysBesideTheOneThatGetsItsName() throws {
        let clients = Self.target("clients"), shop = try Annotated(.postgres, [Self.rejected([Self.customers, clients])])
        let renamed = try shop.annotations.follow([.renameTable(TableRef(database: "public", name: "customers"), to: "clients")])
        #expect(renamed == [Self.column])
        let both = "public.clients (id)\npublic.clients (id)?"
        #expect(try Self.values(shop) == ["refers_not_to": both])
        let decisions = try Self.decisions(shop.annotations.all())
        #expect(decisions.isRejected(clients, for: ["customer_id"], in: Self.orders))
        #expect(decisions.unsettled(in: Self.shopNow).filter { $0.problem == .inDoubt }.map { $0.target } == [clients.description])

        // A decision about another target does not settle it.
        try Self.decide(.reject, Self.people, in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": both + "\npublic.people (id)"])
        try Self.decide(.reject, clients, in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": "public.clients (id)\npublic.people (id)"])
    }

    /// A line in doubt can also be taken back, and it follows a new name.
    @Test func aTargetInDoubtIsKeptUntilItIsDecided() throws {
        let doubted = Annotated.entry("public.customers (id)?\npublic.people (id)", at: Self.column, field: .refersNotTo, state: .dismissed)
        let shop = try Annotated(.postgres, [doubted])
        #expect(try shop.annotations.follow([.renameTable(TableRef(database: "public", name: "customers"), to: "zclients")]).isEmpty)
        #expect(try Self.values(shop) == ["refers_not_to": "public.people (id)\npublic.zclients (id)?"])
        try Self.decide(.takeBack, Self.target("zclients"), in: shop)
        #expect(try Self.values(shop) == ["refers_not_to": "public.people (id)"])
    }

    /// The column got the name of one that is gone, or a version that does not
    /// know the field read the list from a file.
    @Test func aListInDoubtIsDecidedLineByLine() throws {
        let sellers = Self.target("sellers"), lines = [Self.customers, Self.people, sellers].map(\.description)
        let list = Annotated.entry(lines.joined(separator: "\n"), at: Self.column, field: .refersNotTo, state: .suggested)
        let shop = try Annotated(.postgres, [list])
        func unsettled() throws -> [String] {
            let open = try Self.decisions(shop.annotations.all()).unsettled(in: Self.shopNow)
            #expect(open.allSatisfy { $0.problem == .inDoubt })
            return open.map { $0.target }
        }
        #expect(try unsettled() == lines)

        // One that the list does not have, and then one after the other.
        let fourth = Self.target("staff")
        try Self.decide(.reject, fourth, in: shop)
        #expect(try Self.values(shop)["refers_not_to"] == lines.map { $0 + "?" }.joined(separator: "\n") + "\npublic.staff (id)")
        #expect(try unsettled() == lines)
        try Self.decide(.reject, sellers, in: shop)
        #expect(try unsettled() == [lines[0], lines[1]])
        try Self.decide(.takeBack, Self.people, in: shop)
        #expect(try unsettled() == [lines[0]])
        try Self.decide(.confirm, Self.customers, in: shop)
        #expect(try unsettled().isEmpty)
        #expect(try Self.values(shop) == ["refers_to": lines[0], "refers_not_to": "public.sellers (id)\npublic.staff (id)"])
    }

    /// Without another decision being made first.
    @Test func takingBackOneOfAListInDoubtKeepsTheOthers() throws {
        let list = Annotated.entry("public.customers (id)\npublic.people (id)", at: Self.column, field: .refersNotTo, state: .suggested)
        for decision in [RelationshipDecisions.Decision.takeBack, .confirm] {
            let shop = try Annotated(.postgres, [list])
            try Self.decide(decision, Self.people, in: shop)
            #expect(try Self.values(shop)["refers_not_to"] == "public.customers (id)?")
        }
    }

    /// Renamed in another tool, and moved by a person who knows the new name.
    @Test func targetsGoWithATableThatIsMovedByHand() throws {
        let seller = Annotated.place("orders", "seller_id"), name = Annotated.entry("Customers", at: Annotated.place("customers"))
        let shop = try Annotated(.postgres, [
            name, Self.confirmed(Self.customers), Self.rejected([Self.customers, Self.people], at: seller),
            Self.confirmed(Self.target("clients"), at: Annotated.place("notes", "about")),
        ])
        let clients = Annotated.place("clients")
        #expect(try shop.annotations.move(Annotated.place("customers"), to: clients, only: [name], isRenamed: true) == 0)
        let entries = try shop.annotations.all()
        func entry(_ place: Annotated.Place) -> SchemaAnnotation? { entries.first { $0.place == place } }
        #expect(entry(clients)?.value == "Customers" && entry(Self.column)?.value == "public.clients (id)")
        #expect(entry(seller)?.value == "public.clients (id)\npublic.people (id)")
        // Decided since the table has its new name.
        #expect(entry(Annotated.place("notes", "about"))?.state == .confirmed)

        let id = Annotated.place("clients", "id"), elsewhere = Annotated.place("clients", "key", in: "crm")
        #expect(try shop.annotations.move(id, to: Annotated.place("clients", "key"), isRenamed: true) == 0)
        #expect(try shop.annotations.all().first { $0.place == Self.column }?.value == "public.clients (key)")
        // Another schema is a new name too.
        #expect(try shop.annotations.move(clients, to: Annotated.Place(object: elsewhere.object), isRenamed: true) == 0)
        #expect(try shop.annotations.all().first { $0.place == Self.column }?.value == "crm.clients (key)")
    }

    /// The texts belong to another table, and the one they were at is there.
    @Test func targetsStayWhereTheirTableIsStillThere() throws {
        let name = Annotated.entry("Bills", at: Annotated.place("customers"))
        let shop = try Annotated(.postgres, [name, Self.confirmed(Self.customers)])
        #expect(try shop.annotations.move(Annotated.place("customers"), to: Annotated.place("bills"), only: [name]) == 0)
        #expect(try Self.values(shop) == ["display_name": "Bills", "refers_to": "public.customers (id)"])
    }

    // MARK: No names

    @Test func decisionsAreNoNames() throws {
        let seen = AnnotationFacts(type: "integer"), entries = [
            Self.confirmed(Self.customers, seen: seen), Self.rejected([Self.people], seen: seen),
        ]
        for field in [SchemaAnnotation.Field.refersTo, .refersNotTo] { #expect(field.isAnswer && field.isRelationship && !field.isFinding) }
        #expect(!SchemaAnnotation.Field.displayName.isAnswer && !SchemaAnnotation.Field.description.isAnswer)

        let name = Annotated.entry("Customer", at: Self.column)
        let shop = try Annotated(.postgres, catalog: "shop", entries)
        #expect(try shop.annotations.annotations(of: Self.column.object).isEmpty)
        // A comment does not say what a column refers to.
        try shop.annotations.noteComments([(Self.column, "Who bought it")])
        #expect(try Set(shop.annotations.all().map(\.field)) == [.refersTo, .refersNotTo] && shop.annotations.all().allSatisfy { $0.seen == seen })

        // Another database offers its names, and no decisions.
        let other = shop.opened("archive"), objects = [Self.column.object]
        #expect(try other.keptElsewhere(for: objects).isEmpty)
        #expect(try shop.annotations.apply(shop.annotations.merge(Annotated.file([name]))) == 1)
        #expect(try other.keptElsewhere(for: objects).map { $0.annotations } == [[name]])
        // Nor do decisions of its own end the offer.
        #expect(try other.apply(other.merge(Annotated.file(entries))) == 2)
        #expect(try other.keptElsewhere(for: objects).count == 1)
        // They are not lost there: the list of all has them.
        #expect(try other.ofOtherDatabases().map { $0.annotations.count } == [3])
        // The table and the column are free for names that lost theirs.
        let now = Compared.snapshot(.postgres, [Self.table("orders", ["customer_id"])])
        #expect(try other.unattached(in: now).isEmpty)
    }

    @Test func theTypeOfTheColumnIsKept() {
        let orders = Compared.described(Compared.table("orders", [Compared.column("customer_id", "bigint")]), "Sales")
        #expect(AnnotationFacts(relationshipOf: ["customer_id"], in: orders, on: .postgres) == AnnotationFacts(type: "bigint"))
        #expect(AnnotationFacts(relationshipOf: ["shop", "customer_id"], in: orders, on: .postgres) == AnnotationFacts())
    }
}
