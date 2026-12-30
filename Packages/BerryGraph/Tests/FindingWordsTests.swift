import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Words about findings")
struct FindingWordsTests {
    private static let day = Date(timeIntervalSince1970: 1_796_083_200)  // 1 December 2026, 00:00 UTC
    private static let noon = day + 12 * 3_600
    private static let orders = SchemaObjectKey(database: "shop", name: "orders", kind: "table")
    private static let customers = TableRef(database: "shop", name: "customers")

    private static func finding(_ detail: Finding.Detail, at place: SchemaAnnotation.Place? = nil) -> Finding {
        Finding(place: place ?? SchemaAnnotation.Place(object: orders), detail: detail, evidence: Evidence(count: .exact, source: .catalog))
    }

    private static func column(_ name: String) -> SchemaAnnotation.Place { SchemaAnnotation.Place(object: orders, column: name) }

    private static func keyUse(last: Decimal?, limit: Decimal = 2_147_483_647, isCycling: Bool = false) -> SchemaKeyUse {
        SchemaKeyUse(
            column: "id", type: "integer", last: last, first: 0, limit: limit, isCycling: isCycling, unknown: last == nil ? .noRight : nil
        )
    }

    private static func key(_ use: SchemaKeyUse) throws -> Finding {
        finding(try #require(Finding.Detail.nearLimit(use)), at: column("id"))
    }

    /// What the rows of `orders` say about one of its columns, or two.
    private static func check(
        _ withoutParent: Int64, _ count: Evidence.Count = .exact, to table: String = "customers", over columns: [String] = ["customer_id"]
    ) -> RelationshipCheck {
        RelationshipCheck(
            key: ForeignKeyConstraint(
                source: TableRef(database: "shop", name: "orders"), target: TableRef(database: "shop", name: table), ordinal: 0,
                pairs: columns.map { .init(column: $0, referencedColumn: "id") }, isEnforced: nil, isValidated: nil
            ),
            rows: 1_204, empty: 0, withoutParent: withoutParent, declaration: .declared,
            evidence: Evidence(count: count, source: .query, readAt: noon, rowsRead: 1_204)
        )
    }

    private static func idle(_ use: IndexUse) -> Finding { finding(.indexIdle(use, hasExpression: false), at: .index("orders_note", of: orders)) }

    private static let engines: [SchemaSnapshot.Engine] = [.postgres, .mysql, .mariadb, .sqlserver, .sqlite]

    /// Every kind of finding, and every way to say one.
    private static let findings: [Finding] = {
        let kinds: [TableRules.Constraint.Kind?] = [nil] + TableRules.Constraint.Kind.allCases
        let place = SchemaAnnotation.Place.constraint("orders_rule", columns: [], of: orders)
        let used = [
            IndexUse(scans: 0), IndexUse(scans: 0, watchedSince: noon), IndexUse(scans: 0, countsSince: noon),
            IndexUse(scans: 0, countsSince: noon, wasReset: true, watchedSince: noon + 3 * 86_400), IndexUse(scans: 7, lastScan: noon),
        ]
        let seconds = Int64(noon.timeIntervalSince1970)
        let index = SchemaAnnotation.Place.index("orders_note", of: orders)
        var findings: [Finding] = []
        for use in [keyUse(last: 1_954_210_119), keyUse(last: 1_954_210_119, isCycling: true)] {
            if let detail = Finding.Detail.nearLimit(use) { findings.append(finding(detail, at: column("id"))) }
        }
        findings.append(finding(.oldTransactionIDs(age: 1_200_000_000)))
        for kind in kinds {
            findings.append(finding(.constraintOff(kind), at: place))
            findings.append(finding(.constraintUnchecked(kind), at: place))
        }
        let others: [(Finding.Detail, SchemaAnnotation.Place?)] = [
            (.indexBroken(holdsRows: false), index),
            (.indexBroken(holdsRows: true), index),
            (.noPrimaryKey(uniqueKey: nil, isEveryColumnNullable: true), nil),
            (.noPrimaryKey(uniqueKey: ["code"], isEveryColumnNullable: false), nil),
            (.noPrimaryKey(uniqueKey: ["shop", "code"], isEveryColumnNullable: false), nil),
            (.rowsWithoutParent([check(3)], isDeclared: true), place),
            (.rowsWithoutParent([check(3, .sample), check(5, to: "clients")], isDeclared: false), column("customer_id")),
            (.columnAlwaysEmpty(rows: 1_204), column("note")),
            (.likelyRelationship(target: customers, column: "id"), column("customer_id")),
            (
                .keyTypeDiffers(type: "integer", key: customers, keyColumn: "id", keyType: "bigint", isDeclared: true),
                column("customer_id")
            ),
            (.keyTypeDiffers(type: "text", key: customers, keyColumn: "code", keyType: "uuid", isDeclared: false), column("code")),
            (.referenceCycle([customers, TableRef(database: "shop", name: "orders")]), nil),
            (.indexRepeated(by: "orders_note_day", isSame: true), index),
            (.indexRepeated(by: "orders_note_day", isSame: false), index),
            (.foreignKeyUnindexed(columns: ["customer_id"], target: customers), place),
            (.foreignKeyUnindexed(columns: ["customer_id"], target: nil), place),
            (
                .upkeepBehind(SchemaTableHealth(deadRows: 50_000, changedSinceAnalyze: 9_000, lastVacuum: seconds, lastAnalyze: seconds)),
                nil
            ),
            (.upkeepBehind(SchemaTableHealth(changedSinceAnalyze: 9_000)), nil),
        ]
        for engine in engines {
            findings.append(Finding(
                place: index, detail: .indexRepeated(by: "orders_note_day", isSame: true),
                evidence: Evidence(count: .exact, source: .catalog), suggestedSQL: "DROP INDEX orders_note", suggestedFor: engine
            ))
        }
        for obstacle in Finding.DropObstacle.allCases {
            findings.append(finding(.indexRepeated(by: "orders_note_day", isSame: true, obstacle: obstacle), at: index))
        }
        for (detail, place) in others { findings.append(finding(detail, at: place)) }
        for use in used { findings.append(idle(use)) }
        for change in [nil, .table, .target] as [RelationshipCheck.Change?] {
            var guess = finding(.likelyRelationship(target: customers, column: "id"), at: column("customer_id"))
            guess.counted = Finding.Counted(check: check(12), change: change)
            findings.append(guess)
        }
        return findings
    }()

    private static let checks = Finding.Group.allCases.flatMap(\.checks)

    /// An index and a constraint have their name where a column has its own.
    @Test func onlyAFindingAboutAColumnNamesOne() {
        let detail = Finding.Detail.columnAlwaysEmpty(rows: 7)
        let places: [(SchemaAnnotation.Place, String?)] = [
            (Self.column("note"), "note"), (.init(object: Self.orders), nil), (.index("note", of: Self.orders), nil),
            (.constraint(nil, columns: ["note"], of: Self.orders), nil),
        ]
        for (place, column) in places {
            let finding = Self.finding(detail, at: place)
            #expect(finding.column == column && finding.table == Self.orders, "\(place)")
        }
    }

    // MARK: Two languages

    @Test func everyCheckHasWordsInBothLanguages() {
        #expect(Set(Self.findings.map(\.check)) == Set(Self.checks))
        let english = FindingWords.Speech(.english), vietnamese = FindingWords.Speech(folder: "vi", locale: Locale(identifier: "vi_VN"))
        func expect(_ words: (FindingWords.Speech) -> String, _ about: Comment) {
            let texts = [words(english), words(vietnamese)]
            #expect(texts[0] != texts[1], about)
            for text in texts { #expect(!text.isEmpty && !text.contains("%@") && !text.contains("%lld"), about) }
        }
        for finding in Self.findings {
            expect({ FindingWords.title(finding, spoken: $0) }, "\(finding.detail)")
            expect({ FindingWords.explanation(finding, spoken: $0) }, "\(finding.detail)")
        }
        for check in Self.checks + [Finding.Check(rawValue: "of_a_later_version")] {
            expect({ FindingWords.question(check, spoken: $0) }, "\(check)")
            expect({ FindingWords.name(check, spoken: $0) }, "\(check)")
            for count in [1, 14] { expect({ FindingWords.heading(check, count: count, spoken: $0) }, "\(check)") }
        }
    }

    @Test func everyReasonHasWordsInBothLanguages() {
        let english = FindingWords.Speech(.english), vietnamese = FindingWords.Speech(folder: "vi", locale: Locale(identifier: "vi_VN"))
        let reasons: [Evidence.Reason] = [
            .onlyWhenAsked, .readsWholeTable, .tookTooLong, .stopped, .runsView, .viewHoldsNoRows, .noStatistics, .notGiven,
            .failed("timeout"), .missingRight("VIEW SERVER STATE"), .serverDoesNotCount("track_counts = off"), .engineHasNone, .unknown,
            .overLimit(50), .rowsNotChecked, .rowsCheckedInPart, .tableChanged,
        ] + Self.ofReadings
        for reason in reasons {
            for isPartial in [false, true] {
                let words = [english, vietnamese].map { FindingWords.reason(reason, isPartial: isPartial, spoken: $0) }
                #expect(words[0] != words[1] && !words[1].contains("%@"), "\(reason)")
            }
            let uncounted = [english, vietnamese].map { FindingWords.indexUseNotCounted(reason, spoken: $0) }
            #expect(uncounted[0] != uncounted[1] && !uncounted[1].contains("%@"), "\(reason)")
            for tables in [nil, 1, 12] {
                let gap = FindingGap(check: .indexIdle, reason: reason, tables: tables)
                let words = [english, vietnamese].map { FindingWords.notChecked(gap, spoken: $0) }
                #expect(words[0] != words[1] && !words[1].contains("%lld"), "\(gap)")
            }
        }
    }

    private static let ofReadings: [Evidence.Reason] = [
        .stoppedByServer, .connectionLost, .cannotCompare, .serverError(code: "42501"), .serverError(code: nil),
    ]

    /// The words of the server can quote a value of a row, so a reading of
    /// rows keeps the code alone, and there is nothing to hold back.
    @Test func noReasonShowsTheWordsOfTheServer() {
        let person = FindingWords.Speech(folder: "en", locale: Locale(identifier: "en_GB"))
        for reason in Self.ofReadings {
            #expect(FindingWords.reason(reason, in: .english) == FindingWords.reason(reason, spoken: person), "\(reason)")
        }
        #expect(Self.ofReadings.map { FindingWords.reason($0, in: .english) } == [
            "The server stopped the statement", "The connection to the server was lost",
            "The two columns compare text by different rules, so they were not compared",
            "The server reported error 42501", "The server reported an error",
        ])
        #expect(FindingWords.reason(.serverError(code: "42501"), isPartial: true, in: .english)
            == "Counted up to here, then the server reported error 42501")
    }

    @Test func aFailedReadingSaysWhyInSentences() {
        func why(_ reasons: [Evidence.Reason], in language: FindingWords.Language = .english) -> String {
            FindingWords.why(FindingsReport.StatisticsFailure(at: Annotated.now, reasons: reasons), in: language)
        }
        #expect(why([]).isEmpty)
        #expect(why([.tookTooLong, .engineHasNone])
            == "The server did not answer in time, or another session had changed a table and not committed yet. "
            + "This kind of database does not record this.")
        // The words of the server are for the person alone.
        #expect(why([.failed("no such path /srv/db")]) == "It could not be read.")
        #expect(why([.failed("no such path /srv/db")], in: .ofTheApp).contains("/srv/db"))
    }

    @Test func aGapSaysHowMuchWasNotChecked() {
        func words(_ reason: Evidence.Reason, _ tables: Int?) -> String {
            FindingWords.notChecked(FindingGap(check: .indexIdle, reason: reason, tables: tables), in: .english)
        }
        #expect(words(.missingRight("VIEW SERVER STATE"), nil)
            == "Not checked. This login lacks VIEW SERVER STATE, so the server does not give this.")
        #expect(words(.engineHasNone, 1) == "Not checked for 1 table. This kind of database does not record this.")
        #expect(words(.notGiven, 12) == "Not checked for 12 tables. What this check needs was not read.")
        #expect(words(.tookTooLong, 1) == "Not checked for 1 table. "
            + "The server did not answer in time, or another session had changed a table and not committed yet.")
    }

    @Test func whatNobodyCountedIsNotSaidToBeRefused() {
        func words(_ reason: Evidence.Reason) -> String {
            FindingWords.notChecked(FindingGap(check: .rowsWithoutParent, reason: reason, tables: 12), in: .english)
        }
        #expect(words(.rowsNotChecked) == "Not checked for 12 tables. Nobody has checked the rows yet.")
        #expect(words(.tableChanged) == "Not checked for 12 tables. Counted before the columns of a table changed.")
        #expect(words(.rowsCheckedInPart) == "Checked in part for 12 tables. Not every row or column was checked.")
        let one = FindingGap(check: .rowsWithoutParent, reason: .rowsCheckedInPart, tables: 1)
        #expect(FindingWords.notChecked(one, in: .english) == "Checked in part for 1 table. Not every row or column was checked.")
    }

    /// Without the word for the past, the Vietnamese sentence asks to check a
    /// part.
    @Test func whatWasCheckedInPartIsNoRequest() {
        let vietnamese = FindingWords.Speech(folder: "vi", locale: Locale(identifier: "vi_VN"))
        let words = [1, 12].map { tables in
            FindingWords.notChecked(FindingGap(check: .rowsWithoutParent, reason: .rowsCheckedInPart, tables: tables), spoken: vietnamese)
        } + [vietnamese("Checked in part: \(2).")]
        for text in words { #expect(text.hasPrefix("Đã kiểm tra một phần"), "\(text)") }
    }

    /// An error of the server can hold the path of a file.
    @Test func whatTheServerSaidIsNotForAgents() {
        let reason = Evidence.Reason.failed("Can't find file: './d/gone.MYI'")
        #expect(FindingWords.reason(reason, in: .english) == "It could not be read")
        #expect(FindingWords.reason(reason, spoken: FindingWords.Speech(folder: "en", locale: Locale(identifier: "en_GB"))).contains("gone.MYI"))
    }

    /// Also those that no test speaks.
    @Test func bothFilesHaveTheSameSentences() throws {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources")
        let files = try ["en", "vi"].map { language in
            let file = resources.appendingPathComponent("\(language).lproj/Localizable.strings")
            return try #require(NSDictionary(contentsOf: file) as? [String: String])
        }
        #expect(Set(files[0].keys) == Set(files[1].keys))
        for (key, text) in files[0] { #expect(key == text) }
    }

    /// The assistant and agents get these words. They must not depend on the
    /// language or the region of the Mac.
    @Test func englishStaysEnglishOnAVietnameseMac() throws {
        let key = try Self.key(Self.keyUse(last: 1_954_210_119))
        #expect(FindingWords.title(key, in: .english) == "orders.id has used 91% of its numbers")
        #expect(
            FindingWords.explanation(key, in: .english)
                == "The server has counted to 1,954,210,119. The limit is 2,147,483,647, and the column has the type integer. "
                + "After the limit, adding a row that needs a new number fails. Numbers that were given out but not stored count as well."
        )
        #expect(FindingWords.title(Self.idle(IndexUse(scans: 7, lastScan: Self.noon)), in: .english)
            == "This server last used index orders_note of orders on 1 Dec 2026")
        #expect(FindingWords.question(.noPrimaryKey, in: .english) == "Which columns identify one row?")
        #expect(FindingWords.heading(.noPrimaryKey, count: 1_400, in: .english) == "1,400 tables have no primary key")
        #expect(FindingWords.heading(.noPrimaryKey, count: 1, in: .english) == "1 table has no primary key")
    }

    // MARK: What was counted

    /// The number is of one day, so it stands with its day and not in the
    /// title.
    @Test func whatWasCountedStandsWithItsDay() throws {
        let hanoi = try #require(TimeZone(identifier: "Asia/Ho_Chi_Minh"))
        let whole = Self.check(3), part = Self.check(5, .sample, to: "clients")
        let broken = Self.finding(.rowsWithoutParent([whole, part], isDeclared: false), at: Self.column("customer_id"))
        #expect(FindingWords.title(broken, in: .english) == "orders.customer_id has values without a match in customers, clients")
        let words = FindingWords.explanation(broken, in: .english, timeZone: hanoi)
        for check in [whole, part] {
            let counted = RelationshipWords.matches(check, FindingWords.Speech(.english)).joined(separator: " ")
            #expect(words.contains(counted + " Counted on 1 Dec 2026."), "\(words)")
        }

        let pair = Self.finding(.rowsWithoutParent([Self.check(3, over: ["shop", "customer_id"])], isDeclared: true))
        #expect(FindingWords.title(pair, in: .english) == "orders (shop, customer_id) has values without a match in customers")

        let empty = Finding(
            place: Self.column("note"), detail: .columnAlwaysEmpty(rows: 1_204),
            evidence: Evidence(count: .exact, source: .query, readAt: Self.noon, rowsRead: 1_204)
        )
        #expect(FindingWords.title(empty, in: .english) == "No value was found in orders.note")
        #expect(FindingWords.explanation(empty, in: .english, timeZone: hanoi)
            == "Rows with a value in this column: 0 of 1,204. Counted on 1 Dec 2026.")
    }

    /// The screen has the numbers below, with their day and the way to read
    /// the rows again.
    @Test func whatStandsBesideAFindingIsNotSaidAgain() {
        func check(_ missing: Int64?, at day: Date) -> RelationshipCheck {
            RelationshipCheck(
                key: Self.check(3).key, rows: missing == nil ? nil : 1_204, withoutParent: missing,
                evidence: Evidence(count: .exact, source: .query, readAt: day, rowsRead: 1_204)
            )
        }
        func words(_ finding: Finding, _ shown: RelationshipCheck?) -> String { FindingWords.explanation(finding, in: .english, beside: shown) }
        let one = Self.finding(.rowsWithoutParent([Self.check(3)], isDeclared: true), at: Self.column("customer_id"))
        let two = Self.finding(.rowsWithoutParent([Self.check(3), Self.check(5, .sample, to: "clients")], isDeclared: false), at: Self.column("customer_id"))
        for shown in [Self.check(3), check(0, at: Self.noon + 60)] {
            #expect(words(one, shown).isEmpty)
            #expect(words(two, shown).contains("clients") && !words(two, shown).contains("customers"))
        }
        // One from before is of other rows, and without a number it says none.
        for shown in [check(0, at: Self.noon - 60), check(nil, at: Self.noon + 60), nil] {
            #expect(words(one, shown) == words(one, nil) && words(one, nil).contains("customers"))
        }

        var guess = Self.finding(.likelyRelationship(target: Self.customers, column: "id"), at: Self.column("customer_id"))
        let name = words(guess, Self.check(3))
        #expect(name.hasPrefix("The name of the column leads to ") && !name.contains("foreign key"))
        #expect(words(guess, nil) == name + " No foreign key is declared, and no rows were read.")
        guess.counted = Finding.Counted(check: Self.check(3))
        #expect(words(guess, Self.check(3)) == name && words(guess, nil).contains("Counted on "))
    }

    // MARK: No more than is known

    @Test func noTitleSaysUnusedForAnIdleIndex() {
        let idle = Self.findings.filter { $0.check == .indexIdle }
        #expect(idle.count == 5)
        let english = FindingWords.Speech(.english), vietnamese = FindingWords.Speech(folder: "vi", locale: Locale(identifier: "vi_VN"))
        for (speech, claims) in [(english, ["unused", "never", "drop"]), (vietnamese, ["không dùng", "chưa từng", "thừa", "xóa index"])] {
            let words = idle.map { FindingWords.title($0, spoken: speech) + " " + FindingWords.explanation($0, spoken: speech) }
                + [1, 6].map { FindingWords.heading(.indexIdle, count: $0, spoken: speech) } + [FindingWords.name(.indexIdle, spoken: speech)]
            for text in words { #expect(!claims.contains { text.lowercased().contains($0) }, "\(text)") }
        }
    }

    /// 11:30 in the evening of 31 May 2026 in London is the next day in Hanoi.
    @Test func aDayIsOfTheTimeZoneThatIsAskedFor() throws {
        let last = Date(timeIntervalSince1970: 1_780_266_600)
        let used = Self.idle(IndexUse(scans: 3, lastScan: last)), counted = Self.idle(IndexUse(scans: 0, countsSince: last))
        let london = try #require(TimeZone(identifier: "Europe/London")), hanoi = try #require(TimeZone(identifier: "Asia/Ho_Chi_Minh"))
        for (zone, day) in [(london, "31 May 2026"), (hanoi, "1 Jun 2026")] {
            #expect(FindingWords.title(used, in: .english, timeZone: zone).hasSuffix("on \(day)"))
            #expect(FindingWords.explanation(counted, in: .english, timeZone: zone).contains("began on \(day)."))
        }
        #expect(FindingWords.title(used, in: .english) == FindingWords.title(used, in: .english, timeZone: .current))
    }

    @Test func aClusteredIndexThatIsOffStopsTheTable() {
        let place = SchemaAnnotation.Place.index("orders_pkey", of: Self.orders)
        func words(_ holdsRows: Bool) -> String {
            FindingWords.explanation(Self.finding(.indexBroken(holdsRows: holdsRows), at: place), in: .english)
        }
        #expect(words(true) == "The rows of orders are stored in this index, so the table cannot be read or changed until the index is rebuilt.")
        #expect(!words(false).contains("cannot be read"))
    }

    @Test(arguments: [(Decimal(2_147_483_646), "99%"), (Decimal(2_147_483_647), "100%")])
    func aKeyIsNotCalledFullBeforeItIs(last: Decimal, share: String) throws {
        let key = try Self.key(Self.keyUse(last: last))
        #expect(FindingWords.title(key, in: .english) == "orders.id has used \(share) of its numbers")
    }

    @Test func aKeyWithAnUnknownNumberIsNoFinding() {
        #expect(Finding.Detail.nearLimit(Self.keyUse(last: nil)) == nil)
    }

    /// It does not fit an `Int64` or a `Double`.
    @Test func theLimitOfAnUnsignedKeyIsWrittenWhole() throws {
        let limit = try #require(Decimal(string: "18446744073709551615"))
        let key = try Self.key(Self.keyUse(last: 12, limit: limit))
        #expect(FindingWords.explanation(key, in: .english).contains("The limit is 18,446,744,073,709,551,615,"))
    }

    @Test func aResetOfTheCountersIsNotCalledAMissingAnalyze() {
        let words = FindingWords.explanation(Self.finding(.upkeepBehind(SchemaTableHealth(changedSinceAnalyze: 9_000))), in: .english)
        #expect(words == "About 9,000 rows have changed, and no ANALYZE is recorded since the counters of the server began.")
    }

    // MARK: Statements

    /// CONCURRENTLY is of PostgreSQL, and a file has no replica.
    @Test func whatDroppingAnIndexDoesIsSaidWithTheStatementOfItsEngine() {
        func words(_ detail: Finding.Detail, _ engine: SchemaSnapshot.Engine, _ sql: String? = "DROP INDEX orders_note") -> String {
            FindingWords.explanation(
                Finding(
                    place: .index("orders_note", of: Self.orders), detail: detail, evidence: Evidence(count: .exact, source: .catalog),
                    suggestedSQL: sql, suggestedFor: engine
                ),
                in: .english
            )
        }
        let repeated = Finding.Detail.indexRepeated(by: "orders_note_day", isSame: true)
        let idle = Finding.Detail.indexIdle(IndexUse(scans: 0, countsSince: Self.noon), hasExpression: false)
        let standby = "An index that is dropped here is gone on a standby as well.", lock = "DROP INDEX locks the whole table until it is done."
        for detail in [repeated, idle] {
            let warned = words(detail, .postgres), silent = words(detail, .postgres, nil)
            #expect(warned.contains(standby) && warned.contains(lock))
            #expect(!silent.contains("dropped here") && !silent.contains(lock))
        }
        for engine in Self.engines where engine != .postgres {
            let said = words(repeated, engine)
            #expect(!said.contains(standby) && !said.contains("CONCURRENTLY"), "\(engine)")
            #expect(said.contains("gone on the replicas of this server") == (engine != .sqlite), "\(engine)")
        }
    }

    // MARK: Names

    @Test func aTableOfAnotherSchemaIsNamedWithIt() {
        let place = Self.column("customer_id"), other = TableRef(database: "crm", name: "customers")
        #expect(FindingWords.title(Self.finding(.likelyRelationship(target: Self.customers, column: "id"), at: place), in: .english)
            == "orders.customer_id seems to refer to customers.id")
        #expect(FindingWords.title(Self.finding(.likelyRelationship(target: other, column: "id"), at: place), in: .english)
            == "orders.customer_id seems to refer to crm.customers.id")
    }

    @Test func aNameCannotTurnTheSentence() {
        let place = SchemaAnnotation.Place(object: SchemaObjectKey(database: nil, name: "or\u{0}de\u{202E}rs\n", kind: "table"))
        let finding = Self.finding(.noPrimaryKey(uniqueKey: nil, isEveryColumnNullable: false), at: place)
        #expect(FindingWords.title(finding, in: .english) == "orders has no primary key")
    }

    @Test func aConstraintWithoutANameGoesByItsColumns() {
        let place = SchemaAnnotation.Place.constraint(nil, columns: ["shop", "customer_id"], of: Self.orders)
        #expect(FindingWords.title(Self.finding(.constraintOff(nil), at: place), in: .english)
            == "The foreign key (shop, customer_id) of orders is not enforced")
    }

    // MARK: Identity

    @Test func checkWordsFitTheStore() {
        #expect(Self.checks.compactMap(\.known) == Finding.Check.Known.allCases)
        #expect(Finding.Check(rawValue: "of_a_later_version").known == nil)
        for check in Self.checks {
            #expect(check.rawValue.wholeMatch(of: /[a-z0-9_]{1,56}/) != nil, "\(check)")
            #expect(SchemaAnnotation.Field.finding(check).rawValue == "finding_" + check.rawValue)
        }
    }

    @Test func anIndexIsNoColumnOfItsName() {
        let index = SchemaAnnotation.Place.index("note", of: Self.orders)
        #expect(index != Self.column("note") && index.owner == Self.orders && Self.column("note").owner == Self.orders)
        let finding = Self.finding(.indexBroken(holdsRows: false), at: index)
        #expect(finding.table == Self.orders)
        #expect(finding.id == .init(place: index, field: .finding(.indexBroken)))
    }

    @Test func aGapIsKeptWithItsReason() throws {
        let reasons: [Evidence.Reason] = [
            .missingRight("VIEW SERVER STATE"), .serverDoesNotCount("performance_schema = OFF"), .engineHasNone, .failed("timeout"), .notGiven,
            .overLimit(50), .rowsNotChecked, .rowsCheckedInPart, .tableChanged,
        ]
        let gaps = reasons.map { FindingGap(check: .indexIdle, reason: $0, tables: 12) } + [FindingGap(check: .keyNearLimit, reason: .engineHasNone)]
        let kept = try JSONDecoder().decode([FindingGap].self, from: JSONEncoder().encode(gaps))
        #expect(kept == gaps)
    }

    @Test func aReasonOfALaterVersionLeavesTheOthersReadable() throws {
        let stored = """
            [{"check":"index_idle","reason":{"ofALaterVersion":{"_0":3}},"tables":4},{"check":"key_near_limit","reason":{"engineHasNone":{}}}]
            """
        let gaps = try JSONDecoder().decode([FindingGap].self, from: Data(stored.utf8))
        #expect(gaps == [
            FindingGap(check: .indexIdle, reason: .unknown, tables: 4), FindingGap(check: .keyNearLimit, reason: .engineHasNone),
        ])
    }
}
