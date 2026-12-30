import BerryCore
import BerryDriverKit
import BerryDriverPostgres
import Foundation
import Testing

@testable import BerryGraph

@Suite("A relationship checked against the rows")
struct RelationshipCheckTests {
    typealias Engine = SchemaSnapshot.Engine

    /// `orders` with `columns`, and `customers` with the key `id`.
    private static func shop(
        _ engine: Engine = .postgres, column: String = "integer", key: String = "integer", foreignKeys: [TableRules.ForeignKey] = [],
        unknown: [String]? = nil
    ) -> SchemaSnapshot {
        let schema = engine == .sqlite ? nil : "public"
        return Compared.snapshot(engine, [
            Compared.table("customers", in: schema, [Compared.column("id", key, key: true), Compared.column("name", "text")]),
            Compared.table(
                "orders", in: schema, [Compared.column("id", key: true), Compared.column("customer_id", column, nullable: true)],
                rules: TableRules(foreignKeys: foreignKeys, unknown: unknown)
            ),
            Compared.view("open_customers", in: schema, nil),
        ])
    }

    private static func key(
        _ columns: [String] = ["customer_id"], to table: String = "customers", _ referenced: [String?] = ["id"], schema: String? = "public"
    ) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: TableRef(database: schema, name: "orders"), target: TableRef(database: schema, name: table), ordinal: 0,
            pairs: zip(columns, referenced).map { .init(column: $0, referencedColumn: $1) }, isEnforced: nil, isValidated: nil
        )
    }

    private static let all = Evidence(count: .exact, source: .query, rowsRead: 50_000)
    private static let sample = Evidence(count: .sample, source: .query, rowsRead: 50_000, sampleKind: .pages)

    /// What a reading of `key` gives, with one number for each measure that it
    /// was asked for.
    private static func result(
        of key: ForeignKeyConstraint = Self.key(), in snapshot: SchemaSnapshot = Self.shop(), rows: Int64? = 50_000, empty: Int64 = 0,
        withoutParent: Int64?, longest: Int64? = nil, values: RowValues? = nil, _ evidence: Evidence = Self.all
    ) throws -> ReadingResult {
        let reading = try #require(RelationshipCheck.reading(of: key, in: snapshot))
        var listed: [String: RowValues] = [:]
        let numbers = reading.measures.compactMap { measure -> ReadingResult.Number? in
            let value: Int64?
            switch measure {
            case .rows: value = rows
            case .filled: value = rows.map { $0 - empty }
            case .longest: value = longest
            case .withoutParent: value = withoutParent
            case .values(let column, _):
                listed[column] = values
                return nil
            }
            return ReadingResult.Number(measure: measure, value: value, evidence: evidence)
        }
        return ReadingResult(numbers: numbers, values: listed, rowsRead: rows ?? 0, isOver: true)
    }

    private static func values(_ count: Int, withNull: Bool = false, isComplete: Bool = true) -> RowValues {
        let numbers = (0..<count).map { (value: BerryValue.int(Int64(735_101 + $0)), rows: Int64(3)) }
        return RowValues(counts: numbers + (withNull ? [(value: .null, rows: 9)] : []), isComplete: isComplete)
    }

    private static func words(_ check: RelationshipCheck) -> [String] { RelationshipWords.lines(check, in: .english) }

    // MARK: What is read

    @Test func theMeasuresFollowTheTypes() throws {
        let parent = ParentKey(columns: ["customer_id"], parent: TableRef(database: "public", name: "customers"), key: ["id"])
        let numbers = try #require(RelationshipCheck.reading(of: Self.key(), in: Self.shop()))
        #expect(numbers.table == TableRef(database: "public", name: "orders"))
        #expect(numbers.measures == [.rows, .filled("customer_id"), .withoutParent(parent), .values("customer_id", atMost: 20)])
        // The values of a text are not read at all.
        let texts = try #require(RelationshipCheck.reading(of: Self.key(), in: Self.shop(column: "text", key: "character varying(10)")))
        #expect(texts.measures == [.rows, .filled("customer_id"), .withoutParent(parent), .longest("customer_id")])
        // Nothing in the column can be longer than the key takes.
        let short = Self.shop(column: "character varying(8)", key: "character varying(10)")
        #expect(RelationshipCheck.reading(of: Self.key(), in: short)?.measures.count == 3)
        // SQLite keeps longer texts than the type says.
        let file = Self.shop(.sqlite, column: "text", key: "varchar(10)")
        #expect(RelationshipCheck.reading(of: Self.key(schema: nil), in: file)?.measures.count == 3)
    }

    @Test func aKeyThatIsNotUniqueIsNotRead() {
        #expect(RelationshipCheck.reading(of: Self.key(), in: Self.shop()) != nil)
        #expect(RelationshipCheck.reading(of: Self.key(to: "customers", ["name"]), in: Self.shop()) == nil)
        for (table, column) in [("customers", "name"), ("open_customers", "id"), ("nowhere", "id"), ("customers", "gone")] {
            #expect(RelationshipCheck.reading(of: Self.key(to: table, [column]), in: Self.shop()) == nil, "\(table).\(column)")
        }
        #expect(RelationshipCheck.reading(of: Self.key(to: "customers", [nil]), in: Self.shop()) == nil)
    }

    @Test func aUniqueIndexMakesAKeyAndAPartialOneDoesNot() {
        func reading(filter: String?) -> TableReading? {
            var index = TableRules.Index(name: "customers_code", method: "btree", isUnique: true, parts: [.init("code")])
            index.filter = filter
            let snapshot = Compared.snapshot(.postgres, [
                Compared.table("customers", [Compared.column("id", key: true), Compared.column("code")], rules: TableRules(indexes: [index])),
                Compared.table("orders", [Compared.column("customer_id")]),
            ])
            return RelationshipCheck.reading(of: Self.key(to: "customers", ["code"]), in: snapshot)
        }
        #expect(reading(filter: nil) != nil)
        #expect(reading(filter: "(active)") == nil)
    }

    // MARK: What it says

    @Test func noRowWithoutParentIsNotAProof() throws {
        let check = RelationshipCheck(Self.key(), try Self.result(withoutParent: 0), in: Self.shop())
        #expect(check.withoutParent == 0 && check.rows == 50_000)
        #expect(Self.words(check) == [
            "Rows without a match in customers: 0 of 50,000. "
                + "A match can be by chance, so this alone does not show that the one refers to the other.",
            "No foreign key declares it.",
        ])
        let vietnamese = FindingWords.Speech(folder: "vi", locale: Locale(identifier: "vi_VN"))
        for text in Self.words(check) + RelationshipWords.lines(check, spoken: vietnamese) {
            for claim in ["prove", "certain", "confirm", "chứng minh", "chắc chắn", "xác nhận"] {
                #expect(!text.lowercased().contains(claim), "\(text)")
            }
        }
    }

    @Test func aSampleWithoutAHitSaysHowManyRows() throws {
        let none = RelationshipCheck(Self.key(), try Self.result(withoutParent: 0, Self.sample), in: Self.shop())
        #expect(Self.words(none)[0].hasPrefix(
            "Rows without a match in customers: none in the 50,000 rows that were read. The other rows were not read. A match can be by chance"
        ))
        let some = RelationshipCheck(Self.key(), try Self.result(withoutParent: 12, Self.sample), in: Self.shop())
        #expect(Self.words(some)[0]
            == "Rows without a match in customers: 12 of the 50,000 that were read. The other rows were not read.")
        // A count that ended early.
        let part = Evidence(count: .atLeast, source: .query, rowsRead: 50_000, reason: .stopped)
        let early = RelationshipCheck(Self.key(), try Self.result(withoutParent: 12, part), in: Self.shop())
        #expect(Self.words(early)[0]
            == "Rows without a match in customers: at least 12, found in the 50,000 rows that were read. The other rows were not read.")
    }

    @Test func aNumberThatIsMissingIsNotZero() throws {
        let stopped = Evidence(count: .notCounted, reason: .tookTooLong)
        let check = RelationshipCheck(Self.key(), try Self.result(rows: nil, withoutParent: nil, stopped), in: Self.shop())
        #expect(check.rows == nil && check.empty == nil && check.withoutParent == nil && check.differentValues == nil)
        #expect(Self.words(check)[0] == "It is not known how many rows have no match in customers. Not counted, because it took too long.")
        // A zero says nothing without the number of rows.
        let alone = RelationshipCheck(Self.key(), try Self.result(rows: nil, withoutParent: 0), in: Self.shop())
        #expect(Self.words(alone)[0] == "It is not known how many rows have no match in customers.")
        let other = RelationshipCheck(Self.key(), try Self.result(withoutParent: 0), in: Self.shop(unknown: ["foreign_keys"]))
        #expect(other.declaration == nil && Self.words(other).last == "It was not read whether a foreign key declares it.")
    }

    @Test func emptyRowsAreNotOrphans() throws {
        let check = RelationshipCheck(Self.key(), try Self.result(empty: 1_200, withoutParent: 3), in: Self.shop())
        #expect(check.empty == 1_200 && check.withoutParent == 3)
        #expect(Self.words(check)[0]
            == "Rows without a match in customers: 3 of 50,000. Rows without a value in the column: 1,200. They refer to nothing.")
    }

    /// Zero without a match would read like a good sign there.
    @Test func whereNothingWasComparedItIsSaid() throws {
        func words(rows: Int64, empty: Int64 = 0, _ evidence: Evidence) throws -> String {
            Self.words(RelationshipCheck(
                Self.key(), try Self.result(rows: rows, empty: empty, withoutParent: 0, evidence), in: Self.shop()
            ))[0]
        }
        #expect(try words(rows: 0, Self.all) == "There are no rows, so nothing was compared.")
        #expect(try words(rows: 0, Self.sample) == "No row was read, so nothing was compared.")
        let nothing = "Rows with a value in the column: none of the 50,000 that were read, so nothing was compared."
        #expect(try words(rows: 50_000, empty: 50_000, Self.all) == nothing)
        #expect(try words(rows: 50_000, empty: 50_000, Self.sample) == nothing + " The other rows were not read.")
    }

    /// One column of the key without any value is enough.
    @Test func aKeyWithAnEmptyColumnWasNotCompared() throws {
        let (key, snapshot) = Self.shops
        let columns: [ReadingMeasure: Int64] = [.rows: 50_000, .filled("shop_region"): 0, .filled("shop_number"): 50_000]
        func check(_ evidence: Evidence) throws -> RelationshipCheck {
            let reading = try #require(RelationshipCheck.reading(of: key, in: snapshot))
            let numbers = reading.measures.map { ReadingResult.Number(measure: $0, value: columns[$0] ?? 0, evidence: evidence) }
            return RelationshipCheck(key, ReadingResult(numbers: numbers, rowsRead: 50_000, isOver: true), in: snapshot)
        }
        let nothing = "Rows with a value in every column of the key: none of the 50,000 that were read, so nothing was compared."
        let whole = try check(Self.all)
        #expect(whole.empty == 50_000 && whole.withoutParent == 0)
        #expect(Self.words(whole)[0] == nothing)
        #expect(try Self.words(check(Self.sample))[0] == nothing + " The other rows were not read.")
    }

    @Test func fewSmallNumbersAreNamed() throws {
        func check(_ values: RowValues, foreignKeys: [TableRules.ForeignKey] = []) throws -> RelationshipCheck {
            RelationshipCheck(Self.key(), try Self.result(withoutParent: 0, values: values), in: Self.shop(foreignKeys: foreignKeys))
        }
        let few = try check(Self.values(12))
        #expect(few.differentValues == 12)
        #expect(Self.words(few)[1] == "Different values in the rows that were read: 12. So few numbers can match many keys by chance.")
        // NULL is no value.
        #expect(try check(Self.values(12, withNull: true)).differentValues == 12)
        #expect(try check(Self.values(20)).differentValues == 20)
        // There are more than were listed, however many those are.
        for count in [0, 12, 20, 21] { #expect(try check(Self.values(count, isComplete: false)).differentValues == nil, "\(count)") }
        #expect(try Self.words(check(Self.values(21, isComplete: false))).count == 2)
        // The list was not read, so it is not known how many there are.
        let unread = RelationshipCheck(Self.key(), try Self.result(withoutParent: 0), in: Self.shop())
        #expect(unread.rows == 50_000 && unread.differentValues == nil && Self.words(unread).count == 2)
        // A declared key needs no doubt of this kind.
        #expect(try Self.words(check(Self.values(12), foreignKeys: [Compared.key(to: "customers")])).count == 2)
    }

    @Test func aTextThatTheKeyHasNoRoomForIsNamed() throws {
        let snapshot = Self.shop(column: "text", key: "character varying(10)")
        func check(_ longest: Int64) throws -> RelationshipCheck {
            RelationshipCheck(Self.key(), try Self.result(in: snapshot, withoutParent: 4, longest: longest), in: snapshot)
        }
        #expect(try check(10).longText == nil)
        let long = try check(14)
        #expect(long.longText == RelationshipCheck.LongText(longest: 14, limit: 10))
        #expect(Self.words(long)[1] == "The longest value that was read has 14 characters, and the key takes at most 10.")
    }

    /// A server that refuses to compare them gives no number, and the words
    /// say why there is none.
    @Test func differentCollationsAreNotCounted() throws {
        let snapshot = Self.shop(.mysql, column: "varchar(20)", key: "varchar(20)")
        let refused = Evidence(count: .notCounted, reason: .cannotCompare)
        let check = RelationshipCheck(Self.key(), try Self.result(in: snapshot, withoutParent: nil, refused), in: snapshot)
        #expect(check.withoutParent == nil && check.evidence == refused)
        #expect(Self.words(check)[0] == "It is not known how many rows have no match in customers. "
            + "The two columns compare text by different rules, so they were not compared.")
    }

    /// A key over two columns, and the schema that has it.
    private static let shops = (
        key: key(["shop_region", "shop_number"], to: "shops", ["region", "number"]),
        snapshot: Compared.snapshot(.postgres, [
            Compared.table("shops", [Compared.column("number", key: true), Compared.column("region", key: true)]),
            Compared.table("orders", [Compared.column("shop_region"), Compared.column("shop_number")]),
        ])
    )

    @Test func aKeyOverSeveralColumnsComparesWholeValues() throws {
        let (key, snapshot) = Self.shops
        // Whether the same rows lack both is not known from the two numbers.
        let some = RelationshipCheck(key, try Self.result(of: key, in: snapshot, empty: 5, withoutParent: 1), in: snapshot)
        #expect(some.empty == nil && some.emptyRange == 5...10 && some.differentValues == nil)
        #expect(Self.words(some)[0] == "Rows without a match in shops: 1 of 50,000. "
            + "Rows without a value in a column of the key: at least 5. They refer to nothing.")
        let filled = RelationshipCheck(key, try Self.result(of: key, in: snapshot, withoutParent: 1), in: snapshot)
        #expect(filled.empty == 0 && filled.emptyRange == nil)
        // One of the two alone finds several rows.
        #expect(RelationshipCheck.reading(of: Self.key(["shop_region"], to: "shops", ["region"]), in: snapshot) == nil)
    }

    /// As for a foreign key, which such a row satisfies.
    @Test func aPartlyEmptyRowIsNoOrphan() throws {
        let (key, snapshot) = Self.shops
        func check(region: Int64?, number: Int64?, withoutParent: Int64) throws -> RelationshipCheck {
            let filled: [ReadingMeasure: Int64?] = [.rows: 50_000, .filled("shop_region"): region, .filled("shop_number"): number]
            let reading = try #require(RelationshipCheck.reading(of: key, in: snapshot))
            let numbers = reading.measures.map { ReadingResult.Number(measure: $0, value: filled[$0] ?? withoutParent, evidence: Self.all) }
            return RelationshipCheck(key, ReadingResult(numbers: numbers, rowsRead: 50_000, isOver: true), in: snapshot)
        }
        // Where one column alone lacks values, the number is known.
        let one = try check(region: 50_000, number: 48_800, withoutParent: 3)
        #expect(one.empty == 1_200 && one.emptyRange == nil && one.withoutParent == 3)
        #expect(Self.words(one)[0] == "Rows without a match in shops: 3 of 50,000. "
            + "Rows without a value in a column of the key: 1,200. They refer to nothing.")
        // Together they can lack a value in every row.
        let all = try check(region: 20_000, number: 15_000, withoutParent: 0)
        #expect(all.empty == nil && all.emptyRange == 35_000...50_000)
        #expect(Self.words(all)[0].hasSuffix("Rows without a value in a column of the key: at least 35,000. They refer to nothing. "
            + "These can be all rows that were read, and then nothing was compared."))
        // One without any value is enough, whatever is known of the other.
        let none = try check(region: nil, number: 0, withoutParent: 0)
        #expect(none.empty == 50_000 && none.emptyRange == nil)
        // A number that is missing is not zero.
        let unread = try check(region: 50_000, number: nil, withoutParent: 3)
        #expect(unread.empty == nil && unread.emptyRange == nil)
        #expect(Self.words(unread)[0].hasSuffix("Only rows with a value in every column of the key were compared."))
    }

    // MARK: What the database keeps to it

    @Test func theForeignKeyIsSaidAsTheCatalogHasIt() throws {
        func line(_ isEnforced: Bool?, _ isValidated: Bool?) throws -> String? {
            var key = Compared.key(to: "customers")
            (key.isEnforced, key.isValidated) = (isEnforced, isValidated)
            let check = RelationshipCheck(Self.key(), try Self.result(withoutParent: 0), in: Self.shop(foreignKeys: [key]))
            #expect(!Self.words(check)[0].contains("by chance"))
            return Self.words(check).last
        }
        #expect(try line(true, true) == "A foreign key declares it, and the server enforces it.")
        #expect(try line(false, false) == "A foreign key declares it, but the server does not enforce it.")
        #expect(try line(true, false) == "A foreign key declares it, but the server has not checked every row.")
        #expect(try line(true, nil) == "A foreign key declares it. The database does not say whether every row was checked.")
    }

    @Test func aKeyThatLeadsNobodyKnowsWhereIsNotCalledMissing() throws {
        let hidden = Compared.key(to: "customers", isTargetKnown: false)
        let check = RelationshipCheck(Self.key(), try Self.result(withoutParent: 0), in: Self.shop(foreignKeys: [hidden]))
        #expect(check.declaration == nil)
        // One of other columns says nothing about these.
        let other = Compared.key("other", ["id"], to: "customers", isTargetKnown: false)
        let apart = RelationshipCheck(Self.key(), try Self.result(withoutParent: 0), in: Self.shop(foreignKeys: [other]))
        #expect(apart.declaration == .notDeclared)
    }

    @Test func anIndexHelpsWhenItBeginsWithTheColumn() {
        func hasIndex(_ columns: [String], unknown: [String]? = nil) -> Bool? {
            let index = TableRules.Index(name: "i", method: "btree", isUnique: false, parts: columns.map { .init($0) })
            return Compared.snapshot(.postgres, [
                Compared.table("orders", [Compared.column("customer_id")], rules: TableRules(indexes: [index], unknown: unknown)),
            ]).hasIndex(for: Self.key())
        }
        #expect(hasIndex(["customer_id", "day"]) == true)
        #expect(hasIndex(["day", "customer_id"]) == false)
        #expect(hasIndex(["day"], unknown: ["indexes"]) == nil)
    }

    // MARK: Values of rows

    /// They are data of persons. A check goes to the screen, and agents can
    /// get its words.
    @Test func aCheckHoldsNoValue() throws {
        let check = RelationshipCheck(Self.key(), try Self.result(withoutParent: 1, values: Self.values(12)), in: Self.shop())
        var dumped = ""
        dump(check, to: &dumped)
        #expect(check.differentValues == 12)
        for text in [dumped, "\(check)", String(reflecting: check)] + Self.words(check) { #expect(!text.contains("7351"), "\(text)") }
    }

    @Test func everySentenceIsInBothLanguages() throws {
        let evidence = [Self.all, Self.sample, Evidence(count: .notCounted, reason: .stopped)]
        let declarations: [RelationshipCheck.Declaration?] = [nil, .notDeclared, .enforced, .notEnforced, .notChecked, .declared]
        let english = FindingWords.Speech(.english), vietnamese = FindingWords.Speech(folder: "vi", locale: Locale(identifier: "vi_VN"))
        for evidence in evidence {
            for declaration in declarations {
                for (rows, empty, missing) in [(0, 0, 0), (9, 9, 0), (9, 2, 0), (9, 2, 3), (9, nil, 0), (9, nil, 3)] as [(Int64, Int64?, Int64)] {
                    for key in [Self.key(), Self.shops.key] {
                        let range: ClosedRange<Int64>? = key.pairs.count > 1 && empty == nil ? 2...9 : nil
                        let isCounted = evidence.count != .notCounted
                        let check = RelationshipCheck(
                            key: key, rows: isCounted ? rows : nil, empty: isCounted ? empty : nil, emptyRange: isCounted ? range : nil,
                            withoutParent: isCounted ? missing : nil, differentValues: 3, longText: .init(longest: 14, limit: 10),
                            declaration: declaration, evidence: evidence
                        )
                        let texts = [english, vietnamese].map { RelationshipWords.lines(check, spoken: $0) }
                        #expect(texts[0].count == texts[1].count)
                        for (one, other) in zip(texts[0], texts[1]) { #expect(one != other && !other.contains("%"), "\(other)") }
                    }
                }
            }
        }
    }

    // MARK: What a screen keeps

    @Test func theTwoTablesAreEnough() throws {
        let subject = try #require(RelationshipSubject(Self.key())), shop = Self.shop()
        let rows = RelationshipRows(subject, in: shop)
        #expect(rows.reading == RelationshipCheck.reading(of: Self.key(), in: shop) && rows.hasIndex == false)
        let result = try Self.result(withoutParent: 3)
        #expect(rows.check(result) == RelationshipCheck(rows.key, result, in: shop))
        // Of a view, whose rows could have several matches.
        let view = try #require(RelationshipSubject(Self.key(to: "open_customers")))
        #expect(RelationshipRows(view, in: shop).reading == nil)
    }

    @Test func aFindingAboutAKeyLeadsToIt() throws {
        var rule = TableRules.ForeignKey(columns: ["customer_id"], referencedColumns: ["id"])
        (rule.name, rule.referencedSchema, rule.referencedTable, rule.isEnforced) = ("orders_customer", "public", "customers", false)
        let shop = Self.shop(foreignKeys: [rule])
        let rows = try #require(RelationshipRows(ofKeyAt: Annotated.constraint("orders_customer"), in: shop))
        #expect(rows.key.pairs == Self.key().pairs && rows.reading == RelationshipCheck.reading(of: Self.key(), in: shop))
        #expect(rows.check(try Self.result(withoutParent: 3)).declaration == .notEnforced)
        for other in ["orders_total", "(customer_id)"] {
            #expect(RelationshipRows(ofKeyAt: Annotated.constraint(other), in: shop) == nil)
        }
    }

    /// Names are quoted by the dialect, and no value is in the statement.
    @Test func theRowsWithoutAMatchAreSelected() throws {
        let subject = try #require(RelationshipSubject(Self.key()))
        let statement = try #require(RelationshipRows(subject, in: Self.shop()).rowsWithoutParent(in: PostgresDialect()))
        let names = ["orders", "customers"].map { PostgresDialect().qualifiedName(of: TableRef(database: "public", name: $0)) }
        #expect(statement == """
            SELECT c.*
            FROM \(names[0]) AS c
            WHERE c."customer_id" IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM \(names[1]) AS p WHERE p."id" = c."customer_id");
            """)
    }
}
