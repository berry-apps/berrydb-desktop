import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Checks of the rows that were counted")
struct RowChecksTests {
    private typealias Numbers = [TableRef: [Measurements.Kept]]

    private static let orders = TableRef(database: "public", name: "orders")

    /// `orders`, whose `customer_id` can refer to `customers` or `clients`, and
    /// whose `note` and `state` can be empty.
    private static func shop(_ foreignKeys: [TableRules.ForeignKey] = [], key: String = "integer", state: String = "text") -> SchemaSnapshot {
        Compared.snapshot(.postgres, [
            Compared.table("customers", [Compared.column("id", key: true)]),
            Compared.table("clients", [Compared.column("id", key: true)]),
            Compared.table(
                "orders",
                [
                    Compared.column("id", key: true), Compared.column("customer_id", key, nullable: true),
                    Compared.column("note", "text", nullable: true), Compared.column("state", state, nullable: true),
                ],
                rules: TableRules(foreignKeys: foreignKeys)
            ),
        ])
    }

    /// One that the server does not say to have checked, as on MySQL.
    private static func foreignKey(_ name: String? = "orders_customer_fkey", to table: String = "customers") -> TableRules.ForeignKey {
        var key = Compared.key(name, to: table)
        key.isValidated = nil
        return key
    }

    private static func evidence(_ count: Evidence.Count, rows: Int64) -> Evidence {
        Evidence(count: count, source: .query, readAt: Annotated.now, rowsRead: rows)
    }

    /// What a check of the rows of `customer_id` keeps.
    private static func matches(
        _ withoutParent: Int64, _ count: Evidence.Count = .exact, to table: String = "customers", in schema: SchemaSnapshot = Self.shop()
    ) throws -> Numbers {
        let subject = RelationshipSubject(
            table: Annotated.place("orders").object, columns: ["customer_id"],
            target: RelationshipTarget(table: TableRef(database: "public", name: table), columns: ["id"])
        )
        let rows = RelationshipRows(subject, in: schema)
        let number = ReadingResult.Number(
            measure: .withoutParent(try #require(rows.parentKey)), value: withoutParent, evidence: evidence(count, rows: 100)
        )
        return [orders: [Measurements.Kept(number: number, tableMark: rows.marks?.text)]]
    }

    /// What a count of the values of every column that can be empty keeps.
    private static func values(
        note: Int64, _ count: Evidence.Count = .exact, rows: Int64 = 100, in schema: SchemaSnapshot = Self.shop()
    ) throws -> Numbers {
        let table = try #require(schema.objects.first { $0.key.name == "orders" }), mark = Measurements.mark(of: table)
        let filled: [(String, Int64)] = [("customer_id", min(rows, 90)), ("note", note), ("state", rows)]
        return [orders: filled.map { column, value in
            let number = ReadingResult.Number(measure: .filled(column), value: value, evidence: evidence(count, rows: rows))
            return Measurements.Kept(number: number, tableMark: mark)
        }]
    }

    /// What a check of the relationship keeps, with the values of its own column.
    ///
    /// - Parameter more: columns that a person had counted beside it.
    private static func related(filled: Int64 = 90, more: [String] = [], in schema: SchemaSnapshot) throws -> Numbers {
        let kept = try values(note: 5, in: schema)[orders] ?? []
        let own = kept.filter { $0.number.measure == .filled("customer_id") }.map { kept in
            let number = ReadingResult.Number(measure: kept.number.measure, value: filled, evidence: kept.number.evidence)
            return Measurements.Kept(number: number, tableMark: kept.tableMark)
        }
        let others = kept.filter { kept in more.contains { kept.number.measure == .filled($0) } }
        return [orders: own + others].merging(try matches(0, in: schema)) { $0 + $1 }
    }

    private static func report(
        _ numbers: Numbers, in schema: SchemaSnapshot = Self.shop(), answers: [SchemaAnnotation] = []
    ) throws -> FindingsReport {
        try FindingsReport.once(schema, StatsReading(), answers: answers, measurements: numbers, dialect: nil)
    }

    private static func found(_ check: Finding.Check, in report: FindingsReport) -> [Finding] {
        report.items.map(\.finding).filter { $0.check == check }
    }

    private static func gaps(_ check: Finding.Check, in report: FindingsReport) -> [FindingGap] { report.gaps.filter { $0.check == check } }

    private static func decision(_ target: String = "customers", isConfirmed: Bool = true) -> SchemaAnnotation {
        Annotated.entry(
            "public.\(target) (id)", at: Annotated.place("orders", "customer_id"), field: isConfirmed ? .refersTo : .refersNotTo,
            state: isConfirmed ? .confirmed : .dismissed
        )
    }

    // MARK: Rows without a match

    @Test(arguments: [Evidence.Count.exact, .atLeast, .sample])
    func oneRowWithoutParentIsEnough(count: Evidence.Count) throws {
        let schema = Self.shop([Self.foreignKey()]), report = try Self.report(Self.matches(1, count, in: schema), in: schema)
        let finding = try #require(Self.found(.rowsWithoutParent, in: report).first)
        #expect(finding.place == Annotated.constraint("orders_customer_fkey") && finding.evidence == Self.evidence(count, rows: 100))
        guard case .rowsWithoutParent(let checks, isDeclared: true) = finding.detail else { Issue.record("\(finding.detail)"); return }
        #expect(checks.map(\.withoutParent) == [1] && checks.map(\.key.target.name) == ["customers"])
        #expect(Self.gaps(.rowsWithoutParent, in: report).isEmpty && report.ran.contains(.rowsWithoutParent))
        #expect(finding.check.known?.group == .unanswered)
    }

    /// The guess can be wrong, so the number stands with it and says nothing
    /// more.
    @Test func aGuessWithoutParentsIsNoFinding() throws {
        let report = try Self.report(try Self.matches(12)), plain = try Self.report([:])
        #expect(Self.found(.rowsWithoutParent, in: report).isEmpty && Self.gaps(.rowsWithoutParent, in: report).isEmpty)
        let guess = try #require(Self.found(.likelyRelationship, in: report).first), counted = try #require(guess.counted)
        #expect(counted.check.withoutParent == 12 && counted.change == nil)
        let words = FindingWords.explanation(guess, in: .english)
        for sentence in RelationshipWords.matches(counted.check, FindingWords.Speech(.english)) { #expect(words.contains(sentence)) }
        #expect(words.contains("Counted on ") && !words.contains("no rows were read"))

        let before = try #require(Self.found(.likelyRelationship, in: plain).first)
        #expect(before.counted == nil && FindingWords.explanation(before, in: .english).contains("no rows were read"))
        #expect(before.id == guess.id && before.mark == guess.mark && before.evidence == guess.evidence)
    }

    @Test func aGuessSaysThatItsNumberIsFromBeforeAChange() throws {
        let numbers = try Self.matches(12, in: Self.shop(state: "integer"))
        let guess = try #require(Self.found(.likelyRelationship, in: Self.report(numbers)).first)
        #expect(guess.counted?.change == .table)
        #expect(FindingWords.explanation(guess, in: .english).contains(", before the columns of the table changed."))
    }

    /// The table with the number is as it was.
    @Test func aGuessSaysThatTheOtherTableChanged() throws {
        let before = Self.shop(), numbers = try Self.matches(12, in: before)
        let customers = Compared.table("customers", [Compared.column("id", key: true), Compared.column("note", "text")])
        let schema = Compared.snapshot(.postgres, before.objects.map { $0.key.name == "customers" ? customers : $0 })
        let guess = try #require(Self.found(.likelyRelationship, in: Self.report(numbers, in: schema)).first)
        #expect(guess.counted?.change == .target)
        #expect(FindingWords.explanation(guess, in: .english).contains(", before the columns of the table it refers to changed."))
    }

    /// The words of the server say more than that nothing is known.
    @Test func aTableThatCouldNotBeReadSaysWhy() throws {
        var rules = TableRules()
        rules.leaveOpen(["foreign_keys"])
        rules.isBeyondLooks = true
        let schema = Compared.snapshot(.postgres, Self.shop().objects + [
            Compared.table("secret", [], unread: .refused("permission denied")), Compared.table("slow", [], unread: .failed("timeout")),
            Compared.table("gone", [], unread: .noAnswer), Compared.table("later", [Compared.column("id", key: true)], rules: rules),
        ])
        let report = try Self.report(Self.matches(0, in: schema), in: schema, answers: [Self.decision()])
        #expect(Self.gaps(.rowsWithoutParent, in: report) == [
            FindingGap(check: .rowsWithoutParent, reason: .failed("permission denied"), tables: 2),
            FindingGap(check: .rowsWithoutParent, reason: .notGiven, tables: 1),
            FindingGap(check: .rowsWithoutParent, reason: .overLimit(TableLooks.most), tables: 1),
        ])
        // Of these a person had the values of a column counted before.
        let kept = try Self.values(note: 5, in: schema)
        let numbers = Dictionary(uniqueKeysWithValues: ["secret", "slow", "gone"].map { (TableRef(database: "public", name: $0), kept[Self.orders] ?? []) })
        #expect(try Self.gaps(.columnAlwaysEmpty, in: Self.report(numbers, in: schema)) == [
            FindingGap(check: .columnAlwaysEmpty, reason: .failed("permission denied"), tables: 2),
            FindingGap(check: .columnAlwaysEmpty, reason: .notGiven, tables: 1),
        ])
    }

    /// A caller that has no numbers to give did not look.
    @Test func withoutNumbersNothingWasLookedAt() throws {
        let report = try FindingsReport.once(Self.shop([Self.foreignKey()]), StatsReading(), answers: [], dialect: nil)
        for check in [Finding.Check.rowsWithoutParent, .columnAlwaysEmpty] {
            #expect(!report.ran.contains(check) && !report.notAskedFor.contains(check), "\(check.rawValue)")
            #expect(Self.gaps(check, in: report).map(\.tables) == [nil], "\(check.rawValue)")
        }
    }

    @Test func aConfirmedRelationshipIsAFinding() throws {
        let report = try Self.report(try Self.matches(12), answers: [Self.decision()])
        let finding = try #require(Self.found(.rowsWithoutParent, in: report).first)
        #expect(finding.place == Annotated.place("orders", "customer_id"))
        guard case .rowsWithoutParent(let checks, isDeclared: false) = finding.detail else { Issue.record("\(finding.detail)"); return }
        #expect(checks.map(\.withoutParent) == [12] && Self.found(.likelyRelationship, in: report).isEmpty)
        // Another target is another question.
        let other = try Self.report(try Self.matches(12, to: "clients"), answers: [Self.decision("clients")])
        #expect(Self.found(.rowsWithoutParent, in: other).map(\.id) == [finding.id])
        #expect(Self.found(.rowsWithoutParent, in: other).first?.mark != finding.mark)
    }

    @Test func confirmingShowsItWithoutAnotherRun() throws {
        let checked = try CheckedSchema.once(Self.shop(), StatsReading(), measurements: Self.matches(12), dialect: nil)
        func found(_ answers: [SchemaAnnotation]) -> [Finding] { Self.found(.rowsWithoutParent, in: checked.report(answers: answers)) }
        #expect(found([]).isEmpty && found([Self.decision(isConfirmed: false)]).isEmpty)
        #expect(found([Self.decision()]).count == 1)
        #expect(found([]).isEmpty)
    }

    /// The rest of the rows can still have one, so the check looked only in
    /// part.
    @Test(arguments: [Evidence.Count.atLeast, .sample])
    func aPartWithoutAHitIsNotTheWhole(count: Evidence.Count) throws {
        let schema = Self.shop([Self.foreignKey()])
        let declared = try Self.report(Self.matches(0, count, in: schema), in: schema)
        let confirmed = try Self.report(Self.matches(0, count), answers: [Self.decision()])
        let columns = try Self.report(Self.values(note: 0, count))
        let looked = [(declared, .rowsWithoutParent), (confirmed, .rowsWithoutParent), (columns, .columnAlwaysEmpty)] as [(FindingsReport, Finding.Check)]
        for (report, check) in looked {
            #expect(Self.found(check, in: report).isEmpty && report.ran.contains(check))
            #expect(Self.gaps(check, in: report) == [FindingGap(check: check, reason: .rowsCheckedInPart, tables: 1)])
            #expect(FindingWords.unchecked(report.coverage, in: .english).contains("Checked in part: "))
        }
        #expect(try Self.gaps(.rowsWithoutParent, in: Self.report(Self.matches(0, in: schema), in: schema)).isEmpty)
    }

    /// Of a table where one relationship was counted, it is not said that
    /// nobody looked.
    @Test func oneOfTwoRelationshipsIsAPartOfTheTable() throws {
        let schema = Self.shop([Self.foreignKey("a_fkey"), Self.foreignKey("b_fkey", to: "clients")])
        let report = try Self.report(Self.matches(0, in: schema), in: schema)
        #expect(Self.gaps(.rowsWithoutParent, in: report) == [FindingGap(check: .rowsWithoutParent, reason: .rowsCheckedInPart, tables: 1)])
        #expect(report.ran.contains(.rowsWithoutParent))
    }

    /// One reading answers for both keys. An answer at the other one is not
    /// told to have lost its finding, whatever was counted.
    @Test func twoKeysOverTheSameColumnsAreOneRelationship() throws {
        let schema = Self.shop([Self.foreignKey("orders_ibfk_1"), Self.foreignKey("fk_orders_customer")])
        let answers = ["orders_ibfk_1", "fk_orders_customer"].map {
            Annotated.answer("They came with the copy", to: .rowsWithoutParent, at: Annotated.constraint($0))
        }
        let before = try Self.report([:], in: schema).rowsToCheck
        #expect(before.items.map(\.key) == [Annotated.constraint("fk_orders_customer")] && before.neverCounted == 1)
        let report = try Self.report(Self.matches(3, in: schema), in: schema, answers: answers)
        #expect(Self.found(.rowsWithoutParent, in: report).map(\.place) == [Annotated.constraint("fk_orders_customer")])
        #expect(report.noLongerFound.isEmpty)
        #expect(try Self.report(Self.matches(0, in: schema), in: schema, answers: answers).noLongerFound.map { $0.entry } == [answers[1]])
    }

    /// What the server keeps for one of them holds for the rows.
    @Test func aRelationshipWithOneKeyThatIsKeptIsNotAskedFor() throws {
        let schema = Self.shop([Self.foreignKey("a_fkey"), Compared.key("b_fkey", to: "customers")]), report = try Self.report([:], in: schema)
        #expect(Self.gaps(.rowsWithoutParent, in: report).isEmpty && report.rowsToCheck.items.isEmpty)
    }

    /// Nobody can check these, so it is not said that nobody did: a key whose
    /// other table was not read, one that refers to no key, and a relationship
    /// with a view.
    @Test func whatCannotBeReadIsNotAskedFor() throws {
        let columns = [Compared.column("id", key: true), Compared.column("customer_id", nullable: true)]
        func shop(_ keys: [TableRules.ForeignKey]) -> SchemaSnapshot {
            Compared.snapshot(.mysql, [
                Compared.table("customers", [Compared.column("id", key: true), Compared.column("code")]),
                Compared.table("orders", columns, rules: TableRules(foreignKeys: keys)), Compared.view("clients", "SELECT id FROM customers"),
            ])
        }
        var plain = Compared.key(to: "customers", ["code"])
        plain.isValidated = nil
        let reports = [
            try Self.report([:], in: shop([Self.foreignKey(to: "gone")])), try Self.report([:], in: shop([plain])),
            try Self.report([:], in: shop([]), answers: [Self.decision("clients")]),
        ]
        for report in reports {
            #expect(Self.gaps(.rowsWithoutParent, in: report) == [FindingGap(check: .rowsWithoutParent, reason: .notGiven, tables: 1)])
            #expect(report.rowsToCheck.items.isEmpty && !report.ran.contains(.rowsWithoutParent))
        }
    }

    /// Each table is known by its schema.
    @Test func tablesOfOneNameAreToldApart() throws {
        func orders(in schema: String) -> SchemaSnapshot.Object {
            var key = Compared.key(to: "customers", in: schema)
            key.isValidated = nil
            return Compared.table(
                "orders", in: schema, [Compared.column("id", key: true), Compared.column("customer_id", nullable: true)], rules: TableRules(foreignKeys: [key])
            )
        }
        let schemas = ["archive", "public"]
        let schema = Compared.snapshot(
            .postgres, schemas.flatMap { [Compared.table("customers", in: $0, [Compared.column("id", key: true)]), orders(in: $0)] }
        )
        let report = try Self.report(Self.matches(4, in: schema), in: schema)
        #expect(Self.found(.rowsWithoutParent, in: report).map(\.place) == [Annotated.constraint("orders_customer_fkey")])
        #expect(Self.gaps(.rowsWithoutParent, in: report) == [FindingGap(check: .rowsWithoutParent, reason: .rowsNotChecked, tables: 1)])
        #expect(report.rowsToCheck.items.contains { $0.subject.table.database == "archive" } && report.rowsToCheck.neverCounted == 1)
    }

    /// Declared by a foreign key, or confirmed by a person.
    @Test(arguments: [true, false])
    func aKeyOfTwoColumnsIsOneRelationship(isDeclared: Bool) throws {
        let columns = ["shop", "customer"], table = TableRef(database: "public", name: "orders")
        var key = Compared.key("orders_customer_fkey", columns, to: "customers", ["shop", "id"])
        key.isValidated = nil
        let schema = Compared.snapshot(.postgres, [
            Compared.table("customers", [Compared.column("shop", key: true), Compared.column("id", key: true)]),
            Compared.table(
                "orders", [Compared.column("id", key: true)] + columns.map { Compared.column($0, nullable: true) },
                rules: TableRules(foreignKeys: isDeclared ? [key] : [])
            ),
        ])
        let subject = RelationshipSubject(
            table: Annotated.place("orders").object, columns: columns,
            target: RelationshipTarget(table: TableRef(database: "public", name: "customers"), columns: ["shop", "id"])
        )
        let place = SchemaAnnotation.Place.referring(columns, of: subject.table)
        let answers = isDeclared ? [] : [Annotated.entry(subject.target.description, at: place, field: .refersTo)]
        #expect(try Self.report([:], in: schema, answers: answers).rowsToCheck.items.map(\.subject) == [subject])

        let rows = RelationshipRows(subject, in: schema)
        let number = ReadingResult.Number(
            measure: .withoutParent(try #require(rows.parentKey)), value: 2, evidence: Self.evidence(.exact, rows: 100)
        )
        let report = try Self.report([table: [Measurements.Kept(number: number, tableMark: rows.marks?.text)]], in: schema, answers: answers)
        let found = Self.found(.rowsWithoutParent, in: report)
        #expect(found.map(\.place) == [isDeclared ? Annotated.constraint("orders_customer_fkey") : place])
        #expect(found.first.map { FindingWords.title($0, in: .english) } == "orders (shop, customer) has values without a match in customers")
    }

    /// Two keys without a name over the same columns have one place, and an
    /// answer belongs to a place.
    @Test func severalTargetsOfOnePlaceAreOneFinding() throws {
        func finding(_ tables: [String]) throws -> Finding {
            let schema = Self.shop(tables.map { Self.foreignKey(nil, to: $0) })
            let numbers = try tables.reduce(into: Numbers()) { all, table in
                all.merge(try Self.matches(3, to: table, in: schema)) { $0 + $1 }
            }
            let found = Self.found(.rowsWithoutParent, in: try Self.report(numbers, in: schema))
            #expect(found.count == 1)
            return try #require(found.first)
        }
        let one = try finding(["customers", "clients"]), other = try finding(["clients", "customers"])
        #expect(one == other && one.place == Annotated.constraint(nil, ["customer_id"]))
        #expect(FindingWords.title(one, in: .english) == "orders.customer_id has values without a match in clients, customers")
    }

    /// Each has rows of its own, and the place they share leads to none of them.
    @Test func everyKeyOfOnePlaceCanBeCounted() throws {
        let tables = ["customers", "clients"], schema = Self.shop(tables.map { Self.foreignKey(nil, to: $0) })
        let place = Annotated.constraint(nil, ["customer_id"]), before = try Self.report([:], in: schema)
        let items = before.rowsToCheck.items
        #expect(items.count == 2 && before.rowsToCheck.neverCounted == 2 && !Self.gaps(.rowsWithoutParent, in: before).isEmpty)
        #expect(Set(items.map(\.subject.target.table.name)) == Set(tables))
        for item in items {
            #expect(RelationshipRows(item.subject, in: schema).subject == item.subject && item.declaration == .declared)
        }
        #expect(items.map(\.key) == [place, place] && place.isOfUnnamedConstraint && RelationshipRows(ofKeyAt: place, in: schema) == nil)
        // Of one that was declared twice the rows are the same.
        let twice = Self.shop([Self.foreignKey(nil), Self.foreignKey(nil)])
        #expect(RelationshipRows(ofKeyAt: place, in: twice)?.subject?.target.table.name == "customers")
        #expect(!Annotated.constraint("orders_customer_fkey").isOfUnnamedConstraint && !Annotated.place("orders", "customer_id").isOfUnnamedConstraint)

        // One with a finding leaves the other in the list.
        let first = try Self.matches(3, in: schema), broken = try Self.report(first, in: schema)
        #expect(Self.found(.rowsWithoutParent, in: broken).map(\.place) == [place])
        #expect(broken.rowsToCheck.items.map(\.subject.target.table.name) == ["clients"])
        let both = try Self.report(first.merging(try Self.matches(0, to: "clients", in: schema)) { $0 + $1 }, in: schema)
        #expect(both.rowsToCheck.neverCounted == 0 && Self.gaps(.rowsWithoutParent, in: both).isEmpty)
    }

    /// The server has checked such a key and goes on to, so nobody has to
    /// look. Neither a part of the rows nor a count without a hit from before a
    /// change makes it a question.
    @Test func whatTheServerKeepsIsNotAskedFor() throws {
        let schema = Self.shop([Compared.key(to: "customers")])
        let counts = [
            [:], try Self.matches(0, in: schema), try Self.matches(0, .sample, in: schema), try Self.matches(0, in: Self.shop(state: "integer")),
        ] as [Numbers]
        for numbers in counts {
            let report = try Self.report(numbers, in: schema)
            #expect(Self.found(.rowsWithoutParent, in: report).isEmpty && Self.gaps(.rowsWithoutParent, in: report).isEmpty)
            #expect(report.ran.contains(.rowsWithoutParent))
        }
    }

    /// A session can write without the check of foreign keys, and the key
    /// still counts as validated.
    @Test(arguments: [Evidence.Count.exact, .atLeast, .sample])
    func aRowWithoutParentIsAFindingOnAnyKey(count: Evidence.Count) throws {
        let schema = Self.shop([Compared.key(to: "customers")]), report = try Self.report(Self.matches(2, count, in: schema), in: schema)
        let finding = try #require(Self.found(.rowsWithoutParent, in: report).first)
        #expect(finding.place == Annotated.constraint("orders_customer_fkey"))
        guard case .rowsWithoutParent(let checks, isDeclared: true) = finding.detail else { Issue.record("\(finding.detail)"); return }
        #expect(checks.map(\.withoutParent) == [2])
        #expect(Self.gaps(.rowsWithoutParent, in: report).isEmpty && report.ran.contains(.rowsWithoutParent))
    }

    /// The answer was given to a count, so that the server keeps the key does
    /// not say that the rows are gone.
    @Test func anAnswerOnAKeyThatIsKeptWaitsForAWholeCount() throws {
        let schema = Self.shop([Compared.key(to: "customers")])
        let entry = Annotated.answer("They came with the copy", to: .rowsWithoutParent, at: Annotated.constraint("orders_customer_fkey"))
        func gone(_ numbers: Numbers) throws -> [SchemaAnnotation] {
            try Self.report(numbers, in: schema, answers: [entry]).noLongerFound.map { $0.entry }
        }
        #expect(try gone(Self.matches(0, in: schema)) == [entry])
        let unsure = [[:], try Self.matches(0, .sample, in: schema), try Self.matches(3, in: Self.shop(state: "integer"))] as [Numbers]
        for numbers in unsure { #expect(try gone(numbers).isEmpty) }
    }

    // MARK: Columns that are always empty

    @Test func aColumnWithoutAnyValueIsAFinding() throws {
        let report = try Self.report(try Self.values(note: 0)), finding = try #require(Self.found(.columnAlwaysEmpty, in: report).first)
        #expect(finding.place == Annotated.place("orders", "note") && finding.detail == .columnAlwaysEmpty(rows: 100))
        #expect(finding.evidence == Self.evidence(.exact, rows: 100) && finding.mark == nil)
        #expect(Self.found(.columnAlwaysEmpty, in: report).count == 1 && Self.gaps(.columnAlwaysEmpty, in: report).isEmpty)
        #expect(try Self.found(.columnAlwaysEmpty, in: Self.report(try Self.values(note: 1))).isEmpty)
    }

    @Test(arguments: [Evidence.Count.atLeast, .sample])
    func aSampleDoesNotSayAlwaysEmpty(count: Evidence.Count) throws {
        #expect(try Self.found(.columnAlwaysEmpty, in: Self.report(try Self.values(note: 0, count))).isEmpty)
        // One value that was read later is enough to say the opposite.
        let both = try Self.values(note: 0).merging(Self.values(note: 1, count)) { $0 + $1 }
        #expect(try Self.found(.columnAlwaysEmpty, in: Self.report(both)).isEmpty)
    }

    @Test func anEmptyTableHasNoEmptyColumn() throws {
        let report = try Self.report(try Self.values(note: 0, rows: 0))
        #expect(Self.found(.columnAlwaysEmpty, in: report).isEmpty && Self.gaps(.columnAlwaysEmpty, in: report).isEmpty)
    }

    // MARK: What nobody can tell

    @Test func aTableThatChangedIsAGap() throws {
        let earlier = Self.shop(state: "integer"), schema = Self.shop([Self.foreignKey()])
        let numbers = try Self.matches(12, in: earlier).merging(Self.values(note: 0, in: earlier)) { $0 + $1 }
        let report = try Self.report(numbers, in: schema)
        for check in [Finding.Check.rowsWithoutParent, .columnAlwaysEmpty] {
            #expect(Self.found(check, in: report).isEmpty && !report.ran.contains(check))
            #expect(Self.gaps(check, in: report) == [FindingGap(check: check, reason: .tableChanged, tables: 1)])
        }
    }

    /// Two sessions with other search paths read one table.
    @Test func aTypeWithItsSchemaIsNoChange() throws {
        let kept = Self.shop(state: "mood"), live = Self.shop([Self.foreignKey()], state: "public.mood")
        let numbers = try Self.matches(12, in: kept).merging(Self.values(note: 0, in: kept)) { $0 + $1 }
        let report = try Self.report(numbers, in: live)
        for check in [Finding.Check.rowsWithoutParent, .columnAlwaysEmpty] {
            #expect(Self.found(check, in: report).count == 1 && Self.gaps(check, in: report).isEmpty)
        }
    }

    @Test func whatWasNeverCountedIsAGap() throws {
        let schema = Self.shop([Self.foreignKey()]), report = try Self.report([:], in: schema), check = Finding.Check.rowsWithoutParent
        #expect(Self.gaps(check, in: report) == [FindingGap(check: check, reason: .rowsNotChecked, tables: 1)])
        #expect(!report.ran.contains(check) && !report.notAskedFor.contains(check))
        // The numbers could not be looked up, so nobody knows whether there
        // are any.
        let unread = try CheckedSchema(schema, rows: [], gaps: nil, dialect: nil).report(answers: [])
        for check in [Finding.Check.rowsWithoutParent, .columnAlwaysEmpty] {
            #expect(Self.gaps(check, in: unread) == [FindingGap(check: check, reason: .notGiven)] && !unread.ran.contains(check))
        }
    }

    /// Columns are counted only when somebody asks for it, so what nobody asked
    /// for is told neither as a gap nor as looked at.
    @Test func columnsThatNobodyCountedAreNotAskedFor() throws {
        let check = Finding.Check.columnAlwaysEmpty, none = try Self.report([:])
        #expect(none.notAskedFor == [check] && Self.gaps(check, in: none).isEmpty && !none.ran.contains(check))
        let known = Finding.Check.Known.allCases.count
        #expect(none.coverage.possible == known - 1 && !none.coverage.unchecked.contains { $0.check == check })
        #expect(!FindingWords.coverage(none.coverage, in: .english).contains { $0.contains(" of \(known) ") })

        // One table that was counted makes it a check, and says nothing of the
        // others.
        let columns = [Compared.column("id", key: true), Compared.column("note", "text", nullable: true)], shop = Self.shop()
        let schema = Compared.snapshot(.postgres, shop.objects + [Compared.table("notes", columns)])
        let counted = try Self.report(Self.values(note: 5, in: schema), in: schema)
        #expect(counted.notAskedFor.isEmpty && Self.gaps(check, in: counted).isEmpty && counted.ran.contains(check))
        // Where no column can be empty there is nothing to ask for.
        let full = try Self.report([:], in: Compared.snapshot(.postgres, [Compared.table("notes", [Compared.column("id", key: true)])]))
        #expect(full.notAskedFor.isEmpty && full.ran.contains(check) && full.coverage.possible == known)
    }

    /// The catalog of SQLite says that `INTEGER PRIMARY KEY` may be NULL. It is
    /// the ID of the row and never is, unlike a key with an index of its own.
    @Test func theIDOfARowIsNoColumnToCount() throws {
        let check = Finding.Check.columnAlwaysEmpty, id = Compared.column("id", "INTEGER", nullable: true, key: true)
        let note = Compared.column("note", "TEXT", nullable: true), ref = TableRef(name: "orders")
        func report(_ columns: [SchemaDefinition.Column], hasIndex: Bool = false, counted: Bool) throws -> FindingsReport {
            let indexes = hasIndex ? [SchemaDefinition.Index(name: "sqlite_autoindex_orders_1", unique: true, columns: ["id"])] : []
            let table = SchemaSnapshot.Object(
                key: SchemaObjectKey(database: nil, name: "orders", kind: "table"), definition: SchemaDefinition(columns: columns, indexes: indexes),
                rules: TableRules()
            )
            let number = ReadingResult.Number(measure: .filled("note"), value: 0, evidence: Self.evidence(.exact, rows: 100))
            let kept = Measurements.Kept(number: number, tableMark: Measurements.mark(of: table))
            return try Self.report(counted ? [ref: [kept]] : [:], in: Compared.snapshot(.sqlite, [table]))
        }
        let whole = try report([id, note], counted: true)
        #expect(Self.found(check, in: whole).map(\.place.column) == ["note"] && Self.gaps(check, in: whole).isEmpty)
        let alone = try report([id], counted: false)
        #expect(alone.notAskedFor.isEmpty && alone.ran.contains(check))
        let ordinary = try report([id, note], hasIndex: true, counted: true)
        #expect(Self.gaps(check, in: ordinary) == [FindingGap(check: check, reason: .rowsCheckedInPart, tables: 1)])
    }

    /// A check of a relationship counts the values of its own column too, and
    /// no part of the app has a button for the other columns.
    @Test func aRelationshipThatWasCheckedAsksForNoColumn() throws {
        let schema = Self.shop([Self.foreignKey()]), check = Finding.Check.columnAlwaysEmpty
        let related = try Self.report(Self.related(in: schema), in: schema)
        #expect(related.notAskedFor == [check] && Self.gaps(check, in: related).isEmpty && !related.ran.contains(check))
        #expect(related.ran.contains(.rowsWithoutParent))
        // A column that a person had counted makes the others a part.
        let asked = try Self.report(Self.related(more: ["note"], in: schema), in: schema)
        #expect(asked.notAskedFor.isEmpty && asked.ran.contains(check))
        #expect(Self.gaps(check, in: asked) == [FindingGap(check: check, reason: .rowsCheckedInPart, tables: 1)])
        // What the check of the relationship shows of its own column is told, and
        // a check that found something is one of those that ran.
        let empty = try Self.report(Self.related(filled: 0, in: schema), in: schema)
        #expect(Self.found(check, in: empty).map(\.place.column) == ["customer_id"] && Self.gaps(check, in: empty).isEmpty)
        #expect(empty.notAskedFor.isEmpty && empty.ran.contains(check) && empty.coverage.possible == related.coverage.possible + 1)
    }

    /// The server does not look again for the rows that were there before the
    /// change.
    @Test func rowsWithoutParentBeforeAChangeAreAskedForOnAnyKey() throws {
        let schema = Self.shop([Compared.key(to: "customers")]), check = Finding.Check.rowsWithoutParent
        let report = try Self.report(Self.matches(3, in: Self.shop(state: "integer")), in: schema)
        #expect(Self.found(check, in: report).isEmpty && !report.ran.contains(check))
        #expect(Self.gaps(check, in: report) == [FindingGap(check: check, reason: .tableChanged, tables: 1)])
        #expect(report.rowsToCheck.items.map(\.key) == [Annotated.constraint("orders_customer_fkey")])
        #expect(report.rowsToCheck.items.first?.declaration == .enforced && report.rowsToCheck.neverCounted == 0)
    }

    /// The finding has the way to the same rows.
    @Test(arguments: [true, false])
    func whatHasAFindingIsNotListed(isDeclared: Bool) throws {
        let schema = Self.shop(isDeclared ? [Self.foreignKey()] : []), answers = isDeclared ? [] : [Self.decision()]
        let counts = [
            ([:], 1), (try Self.matches(0, in: schema), 1), (try Self.matches(3, in: schema), 0), (try Self.matches(3, in: Self.shop(state: "integer")), 1),
        ] as [(Numbers, Int)]
        for (numbers, listed) in counts {
            #expect(try Self.report(numbers, in: schema, answers: answers).rowsToCheck.items.count == listed)
        }
    }

    @Test func aNumberOfAnUnknownTableIsAGap() throws {
        let schema = Self.shop([Self.foreignKey()])
        let numbers = try Self.matches(12, in: schema).merging(Self.values(note: 0, in: schema)) { $0 + $1 }
            .mapValues { $0.map { Measurements.Kept(number: $0.number, tableMark: nil) } }
        let report = try Self.report(numbers, in: schema)
        for check in [Finding.Check.rowsWithoutParent, .columnAlwaysEmpty] {
            #expect(Self.found(check, in: report).isEmpty)
            #expect(Self.gaps(check, in: report) == [FindingGap(check: check, reason: .notGiven, tables: 1)])
        }
    }

    // MARK: Answers

    @Test func anAnswerHoldsWhenTheNumberChanges() throws {
        let schema = Self.shop([Self.foreignKey()])
        let first = try #require(Self.found(.rowsWithoutParent, in: Self.report(Self.matches(3, in: schema), in: schema)).first)
        let entry = Annotated.answer("They were test orders", to: .rowsWithoutParent, at: first.place, seen: AnnotationFacts(first))
        func report(_ numbers: Numbers) throws -> FindingsReport { try Self.report(numbers, in: schema, answers: [entry]) }

        let more = try report(Self.matches(7, in: schema)).items.first { $0.finding.check == .rowsWithoutParent }
        #expect(more?.state == .answered && more?.answer?.isChanged == false)
        // Only a whole count without such a row says that there is none.
        #expect(try report(Self.matches(0, in: schema)).noLongerFound.map { $0.entry } == [entry])
        for unsure in [try Self.matches(0, .sample, in: schema), try Self.matches(3, in: Self.shop(state: "integer")), [:]] as [Numbers] {
            #expect(try report(unsure).noLongerFound.isEmpty)
        }
    }

    /// Of another column of the table nothing is known, which says nothing
    /// about this one.
    @Test func anAnswerIsJudgedByItsPlace() throws {
        let entry = Annotated.answer("It is of the old shop", to: .columnAlwaysEmpty, at: Annotated.place("orders", "note"))
        var numbers = try Self.values(note: 5)
        numbers[Self.orders]?.removeAll { $0.number.measure == .filled("state") }
        let report = try Self.report(numbers, answers: [entry])
        #expect(Self.gaps(.columnAlwaysEmpty, in: report).map(\.reason) == [.rowsCheckedInPart] && report.ran.contains(.columnAlwaysEmpty))
        #expect(report.noLongerFound.map { $0.entry } == [entry])
        numbers[Self.orders]?.removeAll { $0.number.measure == .filled("note") }
        #expect(try Self.report(numbers, answers: [entry]).noLongerFound.isEmpty)
    }

    /// The column of a relationship is counted with it, and got values since.
    /// Nobody asked for the other columns, so the check is none of those that
    /// ran.
    @Test func anAnswerStaysInSightWhereOnlyARelationshipWasCounted() throws {
        let schema = Self.shop([Self.foreignKey()]), check = Finding.Check.columnAlwaysEmpty
        let own = Annotated.answer("Not used yet", to: check, at: Annotated.place("orders", "customer_id"))
        let note = Annotated.answer("It is of the old shop", to: check, at: Annotated.place("orders", "note"))
        func report(_ numbers: Numbers, in other: SchemaSnapshot? = nil) throws -> FindingsReport {
            try Self.report(numbers, in: other ?? schema, answers: [own, note])
        }
        let empty = try report(Self.related(filled: 0, in: schema))
        #expect(empty.items.first { $0.finding.check == check }?.state == .answered && empty.noLongerFound.isEmpty)
        let filled = try report(Self.related(in: schema))
        #expect(filled.notAskedFor == [check] && filled.noLongerFound.map { $0.entry } == [own])
        #expect(try report([:]).noLongerFound.isEmpty)

        // Another table where nobody can tell takes nothing from that.
        let columns = [Compared.column("id", key: true), Compared.column("note", "text", nullable: true)]
        let both = Compared.snapshot(.postgres, schema.objects + [Compared.table("notes", columns)])
        var numbers = try Self.related(in: both)
        numbers[TableRef(database: "public", name: "notes")] = try Self.values(note: 0, in: both)[Self.orders]
        let unsure = try report(numbers, in: both)
        #expect(!unsure.ran.contains(check) && unsure.notAskedFor.isEmpty && unsure.noLongerFound.map { $0.entry } == [own])
    }

    /// The finding goes with the change, and so does the answer. The gap is what
    /// says so.
    @Test func aColumnThatWasEmptyBeforeAChangeIsAGap() throws {
        let earlier = Self.shop([Self.foreignKey()], state: "integer"), schema = Self.shop([Self.foreignKey()])
        let check = Finding.Check.columnAlwaysEmpty
        let empty = try Self.report(Self.related(filled: 0, in: earlier), in: schema)
        #expect(Self.gaps(check, in: empty) == [FindingGap(check: check, reason: .tableChanged, tables: 1)])
        #expect(empty.notAskedFor.isEmpty && !empty.ran.contains(check))
        let filled = try Self.report(Self.related(in: earlier), in: schema)
        #expect(Self.gaps(check, in: filled).isEmpty && filled.notAskedFor == [check])
    }

    // MARK: Where the numbers come from

    /// The numbers of all tables are looked up at once, and the server hears
    /// nothing.
    @Test func noStatementIsSent() throws {
        let store = try BerryStore(path: ":memory:"), profile = UUID(), schema = Self.shop([Self.foreignKey()])
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        try Compared.record(schema.objects, of: profile, at: Annotated.now, in: store)
        let measurements = Measurements(store: store, profileID: profile, catalog: "shop", placeFingerprint: "here")
        let columns = try #require(schema.objects.first { $0.key.name == "orders" }?.definition?.columns).map(\.asRead)
        let numbers = try Self.values(note: 0, in: schema).values.joined().map(\.number)
        let isKept = try measurements.keep(
            ReadingResult(numbers: numbers, rowsRead: 100, isOver: true), of: TableReading(table: Self.orders, measures: numbers.map(\.measure)),
            columns: columns
        )
        #expect(isKept)

        let sent = StatementLog()
        let (report, read) = try StatementText.$listener.withValue({ sent.append($0) }) {
            try StatementLog.recording(store) {
                try FindingsReport.stored(
                    store, profileID: profile, driver: .postgres, place: nil, answers: [], measurements: measurements, dialect: nil
                )
            }
        }
        #expect(sent.statements.isEmpty)
        #expect(read.filter { $0.contains("FROM measurement") }.count == 1, "\(read)")
        #expect(Self.found(.columnAlwaysEmpty, in: report).map(\.place.column) == ["note"])
    }
}
