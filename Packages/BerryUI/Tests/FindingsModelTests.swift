import BerryDriverKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

@MainActor
@Suite("The list of findings")
struct FindingsModelTests {
    private struct Refused: LocalizedError {
        var errorDescription: String? { "the store is locked" }
    }

    private func loaded(_ report: FindingsReport?) async -> FindingsModel {
        let model = FindingsModel()
        await model.load { _ in report }
        return model
    }

    private func rows(_ model: FindingsModel) -> [FindingsModel.RowID] { model.sections.flatMap { $0.rows.map { $0.id } } }

    private func headings(_ model: FindingsModel) -> [FindingsModel.Heading] {
        model.sections.flatMap { $0.rows }.compactMap { row in
            if case .heading(let heading) = row { heading } else { nil }
        }
    }

    private func titles(_ model: FindingsModel) -> [String] { headings(model).map { FindingsText.heading($0) } }

    private static let many = (1...214).map { FoundThings.withoutKey(String(format: "t%03d", $0)) }

    // MARK: Rows

    @Test func oneRowForEachCheck() async {
        let model = await loaded(FoundThings.report([
            FoundThings.nearLimit("orders"), FoundThings.nearLimit("bills"), FoundThings.withoutKey("a"), FoundThings.withoutKey("b"),
            FoundThings.likely("orders", "customer", to: "customers"), FoundThings.repeated("i", of: "a", by: "j"),
        ]))
        #expect(model.sections.map { $0.group } == [.stopsWork, .unanswered, .tidy])
        // One finding of a check needs no line above it.
        #expect(headings(model).map { $0.check } == [.keyNearLimit, .noPrimaryKey])
        // Only what can stop work is open from the start.
        #expect(rows(model).count == 6)
        model.setOpen(.check(.keyNearLimit), false)
        model.setOpen(.check(.noPrimaryKey), true)
        #expect(rows(model).count == 6)
        #expect(rows(model).contains(.finding(FoundThings.withoutKey("a").id)))
        #expect(Set(rows(model)).count == rows(model).count)
    }

    /// A line that opens to a single other one says nothing of its own.
    @Test func aLoneFindingNamesItsTable() async throws {
        let model = await loaded(FoundThings.report([FoundThings.nearLimit("orders"), FoundThings.withoutKey("a")]))
        #expect(model.sections.map { $0.rows.count } == [1, 1])
        for (section, table) in zip(model.sections, ["orders", "a"]) {
            guard case .finding(let item, let isAlone)? = section.rows.first else {
                Issue.record("\(rows(model))")
                return
            }
            #expect(isAlone && item.finding.table.name == table)
        }
    }

    /// Where others were answered, an urgent one stands alone all the same.
    @Test func theLastOpenFindingOfSeveral() async {
        let model = await loaded(FoundThings.report([
            FindingsReport.Item(finding: FoundThings.nearLimit("orders")), FoundThings.answered(FoundThings.nearLimit("bills"), "In May"),
            FindingsReport.Item(finding: FoundThings.withoutKey("a")), FoundThings.answered(FoundThings.withoutKey("b"), "A log"),
        ]))
        #expect(rows(model) == [.finding(FoundThings.nearLimit("orders").id), .check(.noPrimaryKey)])
        #expect(titles(model) == ["\(FindingWords.name(.noPrimaryKey)): 1 of 2"])
    }

    @Test func rowsAreCutAtTwentyWithTheRealNumber() async {
        let model = await loaded(FoundThings.report(Self.many))
        #expect(titles(model) == [FindingWords.heading(.noPrimaryKey, count: 214)])
        model.setOpen(.check(.noPrimaryKey), true)
        #expect(rows(model).count == 22)
        guard case .rest(_, let count)? = model.sections.last?.rows.last else {
            Issue.record("no way to the others")
            return
        }
        #expect(count == 214)
        #expect(model.use(.rest(.noPrimaryKey)))
        #expect(rows(model).count == 215)
        // The keyboard goes on where the row was.
        #expect(model.selection == .finding(Self.many[20].id))
    }

    // MARK: Filter and search

    @Test func everyFindingIsUnderOneFilter() async {
        let old = FindingsReport.Item(finding: FoundThings.withoutKey("d"), dismissedBefore: FoundThings.day)
        let model = await loaded(FoundThings.report([
            FindingsReport.Item(finding: FoundThings.withoutKey("a")), FoundThings.answered(FoundThings.withoutKey("b"), "By its number"),
            FoundThings.answered(FoundThings.withoutKey("c"), "A log", setAside: true), old,
        ]))
        #expect(model.counts == [.open: 1, .answered: 1, .setAside: 2, .noLongerFound: 0])
        // “1 table has no primary key” would not be true: four have none.
        #expect(titles(model) == ["\(FindingWords.name(.noPrimaryKey)): 1 of 4"])
        model.filter = .setAside
        #expect(titles(model) == ["\(FindingWords.name(.noPrimaryKey)): 2 of 4"])
    }

    /// What has lost its effect stands with what is open, since nothing else
    /// says so.
    @Test func aDecisionThatDoesNotCountIsInSight() async throws {
        let gone = FoundThings.decision("orders", "customer", "clients", confirmed: true)
        let none = FoundThings.decision("orders", "customer", "customers", confirmed: false)
        let known = FoundThings.decided([gone, none], in: FoundThings.shop)
        #expect(known.unsettled.map { $0.problem } == [.noTarget] && known.standing.map { $0.isConfirmed } == [false])
        let model = await loaded(FoundThings.report([], decided: 1, relationships: known))
        #expect(model.decided.flatMap { $0.unsettled } == known.unsettled)
        let unsettled = try #require(known.unsettled.first)
        #expect(RelationshipText.title(unsettled) == "shop.orders.customer → shop.clients.id")
        model.selection = model.decided.first?.id
        #expect(model.selection != nil)
        // No check found it, so it is not counted as a finding.
        #expect(model.counts[.open] == nil && model.counts[.answered] == 1)
        let report = try #require(model.report)
        #expect(FindingsText.nothing(.open, in: report) == L("No finding is open. Each one was answered or set aside."))
        model.search = "bills"
        #expect(model.decided.isEmpty && model.selection == nil)
        model.search = "orders"
        model.filter = .answered
        #expect(model.decided.flatMap { $0.standing }.map { $0.subject.target.table.name } == ["customers"])
    }

    /// The decision stays in the list, and is no longer one of those that the
    /// assistant hears to have no key.
    @Test func aKeyThatIsDeclaredLaterIsSaid() async {
        let entry = FoundThings.decision("orders", "customer", "customers", confirmed: true)
        let key = ForeignKeyConstraint(
            source: TableRef(database: "shop", name: "orders"), target: TableRef(database: "shop", name: "customers"), ordinal: 0,
            pairs: [.init(column: "customer", referencedColumn: "id")], isEnforced: true, isValidated: true
        )
        func known(_ keys: [TableRules.ForeignKey]) -> DecidedRelationships {
            let shop = FoundThings.shop
            let objects = shop.objects.map { object in
                SchemaSnapshot.Object(
                    key: object.key, definition: object.definition, rules: TableRules(foreignKeys: object.key.name == "orders" ? keys : [])
                )
            }
            let now = SchemaSnapshot(
                engine: shop.engine, version: shop.version, readAt: shop.readAt, schemas: shop.schemas, objects: objects, facts: shop.facts
            )
            return FoundThings.decided([entry], in: now)
        }
        let before = await loaded(FoundThings.report([], decided: 1, relationships: known([])))
        #expect(before.forAssistant.confirmed == 1)
        let after = await loaded(FoundThings.report([], decided: 1, relationships: known([TableRules.ForeignKey(key)])))
        #expect(after.forAssistant.confirmed == 0 && after.report?.relationships?.standing.map { $0.isDeclared } == [true])
    }

    @Test func aSearchFindsTablesAndOpensTheirChecks() async {
        let circle = FoundThings.circle(["a_first", "t150_parent"])
        let model = await loaded(FoundThings.report(Self.many + [circle]))
        #expect(model.canSearch)
        model.search = " T15 "
        // Ten tables under one heading, and the circle.
        #expect(rows(model).count == 12)
        #expect(rows(model).last == .finding(circle.id))
        #expect(titles(model).first == "\(FindingWords.name(.noPrimaryKey)): 10 of 214")
        model.setOpen(.check(.noPrimaryKey), false)
        #expect(rows(model).count == 2)
        model.search = "nowhere"
        #expect(model.sections.isEmpty)
        #expect(model.canSearch)
        // The rows are as they were before the search.
        model.search = ""
        #expect(rows(model) == [.check(.noPrimaryKey), .finding(circle.id)])
    }

    /// A check of its rows can be in it.
    @Test func aFindingOpenedInASearchStaysOpenAfterIt() async {
        let model = await loaded(FoundThings.report(Self.many)), first = FindingsModel.RowID.finding(Self.many[0].id)
        model.search = "t001"
        model.setOpen(first, true)
        model.search = ""
        #expect(model.isOpen(.check(.noPrimaryKey)) && model.isOpen(first) && rows(model).contains(first))
    }

    /// Outside a search only the first rows are listed.
    @Test func aFindingBehindTheFirstRowsStaysInSight() async {
        let model = await loaded(FoundThings.report(Self.many)), last = FindingsModel.RowID.finding(Self.many[213].id)
        model.search = "t214"
        model.setOpen(last, true)
        model.search = ""
        #expect(model.isOpen(last) && rows(model).contains(last))
    }

    /// It had no heading that anybody could have opened.
    @Test func aLoneFindingStaysInSightBesideAnother() async throws {
        let likely = FoundThings.likely("orders", "customer", to: "customers"), row = FindingsModel.RowID.finding(likely.id)
        let place = try #require(RelationshipPlace(likely)), model = await loaded(FoundThings.report([likely]))
        model.setOpen(row, true)
        #expect(model.openRow(of: place) == row && model.holdsRow(of: place))
        model.filter = .answered
        #expect(model.openRow(of: place) == nil && model.holdsRow(of: place))
        model.filter = .open
        await model.load { _ in FoundThings.report([likely, FoundThings.likely("bills", "customer", to: "customers")]) }
        #expect(rows(model).contains(.check(.likelyRelationship)) && model.openRow(of: place) == row)
        // Whoever closes the heading closes its rows.
        model.setOpen(.check(.likelyRelationship), false)
        #expect(model.openRow(of: place) == nil && !model.holdsRow(of: place))
    }

    /// The keys would open and close it.
    @Test func aRowThatIsOutOfSightIsNotSelected() async {
        let model = await loaded(FoundThings.report(Self.many)), first = FindingsModel.RowID.finding(Self.many[0].id)
        model.setOpen(.check(.noPrimaryKey), true)
        #expect(model.heading(of: first) == .check(.noPrimaryKey) && model.heading(of: .check(.noPrimaryKey)) == nil)
        for hide in [{ model.search = "t2" }, { model.filter = .answered }, { model.setOpen(.check(.noPrimaryKey), false) }] {
            model.selection = first
            hide()
            #expect(model.selection == nil)
            model.search = ""
            model.filter = .open
            model.setOpen(.check(.noPrimaryKey), true)
        }
        model.showUnchecked()
        model.search = "t2"
        #expect(model.selection == .unchecked && model.isOpen(.unchecked))
    }

    @Test func aSchemaIsNamedOnlyWhereThereAreSeveral() async {
        let one = await loaded(FoundThings.report([FoundThings.withoutKey("a"), FoundThings.withoutKey("b")]))
        let two = await loaded(FoundThings.report([FoundThings.withoutKey("a"), FoundThings.withoutKey("a", in: "audit")]))
        #expect(!one.hasSeveralSchemas)
        #expect(two.hasSeveralSchemas)
    }

    // MARK: What was not looked at

    @Test func nothingFoundNamesTheChecksThatRan() async {
        let report = FoundThings.report([Finding](), gaps: FoundThings.sqliteGaps), model = await loaded(report)
        #expect(model.sections.isEmpty)
        #expect(FindingsText.nothing(.open, in: report) == "The 8 checks that ran found nothing.")
    }

    /// No reading will ever let them run, so nothing failed.
    @Test func whatTheEngineCannotHaveIsNotCountedAsLeftOut() async {
        let coverage = FoundThings.report([Finding](), gaps: FoundThings.sqliteGaps, statistics: nil).coverage
        #expect(coverage.ran.count == 8 && coverage.unchecked.isEmpty && coverage.notForEngine.count == 7)
        #expect(FindingWords.coverage(coverage) == ["8 of 8 checks ran."])
        #expect(FindingWords.notForEngine(7) == "7 other checks do not apply to this kind of database.")
        #expect(FindingWords.notForEngine(1) == "1 other check does not apply to this kind of database.")

        // The names are one step away, for the mouse and the keys.
        let model = await loaded(FoundThings.report([Finding](), gaps: FoundThings.sqliteGaps, statistics: nil))
        model.click(.notForEngine)
        #expect(model.isOpen(.notForEngine) && model.selection == .notForEngine)
        // A check that some tables did not let run is another thing.
        let part = FoundThings.report([Finding](), gaps: [FindingGap(check: .keyNearLimit, reason: .engineHasNone, tables: 3)]).coverage
        #expect(part.notForEngine.isEmpty && part.unchecked.map { $0.check } == [.keyNearLimit])
    }

    @Test func timeOfTheStatisticsIsSaidWhereItSaysMore() {
        func said(_ statistics: Date?, _ gaps: [FindingGap] = []) -> String? {
            FindingsText.statistics(FoundThings.report([Finding](), gaps: gaps, statistics: statistics))
        }
        #expect(said(FoundThings.day) == nil)
        #expect(said(FoundThings.day - 86_400)?.hasPrefix("Statistics read at: ") == true)
        #expect(said(nil) == "Statistics: not read")
        // SQLite keeps none that a check looks at.
        #expect(said(nil, FoundThings.sqliteGaps) == nil)
    }

    @Test func numberOfChecksIsSaidWhereNotEachOfThemRan() {
        func lines(_ gaps: [FindingGap]) -> [String] {
            FindingWords.coverage(FoundThings.report([Finding](), gaps: gaps).coverage, saysWhole: false)
        }
        #expect(lines([]).isEmpty)
        #expect(lines([FindingGap(check: .indexIdle, reason: .notGiven)]) == ["14 of 15 checks ran."])
        #expect(lines(FoundThings.sqliteGaps) == ["8 of 8 checks ran."])
    }

    /// No gap names what the checks did not get to see.
    @Test func whatTheAccountDoesNotSeeIsSaid() {
        let nothing = [FindingsReport.Item]()
        let whole = FoundThings.report(nothing, seesEverything: true), listed = FoundThings.report(nothing, schemas: nil)
        for report in [whole, listed] {
            #expect(FindingWords.coverage(report.coverage).count == 1)
            #expect(FindingsText.nothing(.open, in: report) == "The 15 checks that ran found nothing.")
        }
        let part = FoundThings.report(nothing, seesEverything: false, schemas: ["audit", "shop"]), lines = FindingWords.coverage(part.coverage)
        #expect(lines.count == 3 && lines[1].contains("audit, shop"))
        #expect(lines.last?.contains("may not see every table and view") == true)
        #expect(FindingsText.nothing(.open, in: part) == "The 15 checks that ran found nothing in what this account sees.")
    }

    /// An account without a right to any table looks like an empty database.
    @Test func withoutTablesNothingIsCalledFound() {
        let known: [Bool?] = [false, nil]
        for sees in known {
            let report = FindingsReport(items: [], ran: [], schemaReadAt: FoundThings.day, isWithoutTables: true, seesEverything: sees)
            #expect(FindingsText.nothing(.open, in: report) == "The last check found no table or view that this account can see.")
        }
    }

    /// One that left out some tables ran, and says which it left out.
    @Test func aCheckThatRanInPartIsInBothLists() async {
        let gap = FindingGap(check: .keyNearLimit, reason: .missingRight("USAGE"), tables: 12)
        let report = FoundThings.report([Finding](), gaps: [gap]), model = await loaded(report)
        #expect(report.ran.contains(.keyNearLimit))
        #expect(model.report?.coverage.unchecked.map { $0.check } == [.keyNearLimit])
        #expect(FindingWords.unchecked(report.coverage) == "Checked in part: 1.")
        let left = FoundThings.report([Finding](), gaps: [gap, FindingGap(check: .indexIdle, reason: .notGiven)])
        #expect(FindingWords.unchecked(left.coverage) == "Not checked: 1. Checked in part: 1.")
        #expect(FindingWords.notChecked(gap).contains("12"))
    }

    @Test func everyGapHasAReason() {
        let reasons: [Evidence.Reason] = [
            .notGiven, .missingRight("VIEW SERVER STATE"), .serverDoesNotCount("performance_schema = OFF"), .engineHasNone, .unknown,
        ]
        let gaps = FoundThings.checks.flatMap { check in reasons.map { FindingGap(check: check, reason: $0, tables: 3) } }
        let left = FoundThings.report([Finding](), gaps: gaps).coverage.unchecked
        #expect(left.map { $0.check } == FoundThings.checks)
        for unchecked in left {
            let words = unchecked.gaps.map { FindingWords.notChecked($0) }
            #expect(Set(words).count == reasons.count, "\(words)")
        }
    }

    /// The first question about a database that somebody takes over.
    @Test func whetherAnythingCanStopWorkIsAlwaysSaid() {
        let nothing = [Finding](), urgent = FoundThings.nearLimit("orders")
        func said(_ report: FindingsReport, isFound: Bool = false) -> String? { FindingsText.urgent(report, isFound: isFound) }
        let tidy = [FoundThings.withoutKey("logs")], all = Finding.Group.stopsWork.checks
        #expect(said(FoundThings.report(tidy)) == "The 5 checks found nothing.")
        // The empty list says it of all checks.
        #expect(said(FoundThings.report(nothing)) == nil)
        #expect(said(FoundThings.report(tidy, seesEverything: false))
            == "The 5 checks found nothing in what this account sees.")
        #expect(said(FoundThings.report(nothing, gaps: all.map { FindingGap(check: $0, reason: .notGiven) })) == "None of the 5 checks ran.")
        let file = FoundThings.report(nothing, gaps: FoundThings.sqliteGaps)
        #expect(said(file) == "The checks for this do not apply to this kind of database." && !FindingsText.isPartOfUrgentLeft(file))
        // As on MariaDB, which can only have a key near its limit.
        let others = all.filter { $0 != .keyNearLimit }.map { FindingGap(check: $0, reason: .engineHasNone) }
        #expect(said(FoundThings.report(tidy, gaps: others)) == "The check for this found nothing.")
        #expect(said(FoundThings.report(tidy, gaps: others, seesEverything: false))
            == "The check for this found nothing. This account may not see every table and view.")
        let unread = FindingGap(check: .keyNearLimit, reason: .notGiven)
        #expect(said(FoundThings.report(tidy, gaps: others + [unread])) == "The check for this did not run.")
        let gaps = [Finding.Check.keyNearLimit, .indexBroken].map { FindingGap(check: $0, reason: .notGiven) }
        #expect(said(FoundThings.report(nothing, gaps: gaps)) == "3 of 5 checks ran and found nothing.")
        #expect(said(FoundThings.report([urgent], gaps: [gaps[1]]), isFound: true) == "4 of 5 checks ran.")
        #expect(said(FoundThings.report([urgent]), isFound: true) == nil)
        // It found something, though nobody has to look at it now.
        let answered = FoundThings.report([FoundThings.answered(urgent, "It is replaced in May")])
        #expect(said(answered) == "No finding is open here. Answered: 1.")
        // Only those that can stop work are counted.
        let aside = ["bills", "visits"].map { FoundThings.answered(FoundThings.nearLimit($0), "Enough for years", setAside: true) }
        let other = FoundThings.answered(FoundThings.withoutKey("logs"), "Only a log", setAside: true)
        #expect(said(FoundThings.report(answered.items + aside + [other])) == "No finding is open here. Set aside: 2. Answered: 1.")
        let part = FoundThings.report(nothing, gaps: [FindingGap(check: .keyNearLimit, reason: .missingRight("USAGE"), tables: 12)])
        #expect(said(part) == "The 5 checks found nothing. Not every table was looked at." && FindingsText.isPartOfUrgentLeft(part))
        // Without a table nothing could be found.
        #expect(said(FindingsReport(items: [], ran: [], schemaReadAt: FoundThings.day)) == nil)
    }

    /// Every finding was answered, which is not the same as none.
    @Test func anEmptyListSaysWhy() {
        let answered = FoundThings.report([FoundThings.answered(FoundThings.withoutKey("a"), "By its number")])
        let texts = FindingsModel.Filter.allCases.map { FindingsText.nothing($0, in: answered) }
        #expect(Set(texts).count == texts.count)
        #expect(!texts.contains { $0.contains("found nothing") })
    }

    /// A 0 beside a failure or before the first reading would say that nothing
    /// is wrong.
    @Test func filterHasNoNumberWhileNothingIsKnown() {
        for filter in FindingsModel.Filter.allCases {
            let name = FindingsText.title(filter, count: nil)
            #expect(!name.contains { $0.isNumber || $0 == "(" })
            #expect(FindingsText.title(filter, count: 0) == name + " (0)")
        }
    }

    /// A number for the whole database says nothing about any table of it.
    @Test func noScoreOnTheScreen() {
        let reports = [FoundThings.report([Finding]()), FoundThings.report(Self.many), FoundThings.report([Finding](), gaps: FoundThings.sqliteGaps)]
        let texts = reports.flatMap { report in
            FindingsModel.Filter.allCases.map { FindingsText.nothing($0, in: report) } + FindingWords.coverage(report.coverage)
        } + Finding.Group.allCases.map { FindingsText.title($0) } + FoundThings.checks.map { FindingWords.heading($0, count: 3) }
        for word in ["score", "/100", "%", "health", "fine", "good"] {
            let using = texts.filter { $0.localizedCaseInsensitiveContains(word) }
            #expect(using.isEmpty, "\(word)")
        }
    }

    @Test func daysOfWatchingAreNamedOnlyWhileTheyAreTooFew() {
        let days = IndexUse.daysToWatch
        // Nothing reads a production database again by itself.
        #expect(!FindingsText.waiting(IndexesWaiting(indexes: 212, daysWatched: 3), isOneReading: true).contains("3 of \(days)"))
        #expect(FindingsText.waiting(IndexesWaiting(indexes: 212, daysWatched: 3)).contains("3 of \(days)"))
        for watched in [nil, 0, days, days + 15] {
            let text = FindingsText.waiting(IndexesWaiting(indexes: 1, daysWatched: watched))
            #expect(!text.contains(" of \(days)"), "\(text)")
        }
    }

    @Test func aFailedReadingIsSaidWithItsTime() {
        let failure = FindingsReport.StatisticsFailure(at: FoundThings.day, reasons: [.tookTooLong])
        let time = "The last reading of the statistics (\(ReadTime.text(FoundThings.day))) failed."
        #expect(FindingsText.failure(failure) == time + " " + FindingWords.why(failure))
        #expect(FindingsText.failure(FindingsReport.StatisticsFailure(at: FoundThings.day, reasons: [])) == time)
    }

    // MARK: Answers

    @Test func whetherItChangedIsSaidOnlyWhereItCanBeKnown() throws {
        let marked = FoundThings.withoutKey("a"), unmarked = FoundThings.circle(["a", "b"])
        func words(_ finding: Finding, _ isChanged: Bool?) throws -> String? {
            let answer = try #require(FoundThings.answered(finding, "Yes", isChanged: isChanged).answer)
            return FindingsText.change(answer, of: finding)
        }
        let changed = try words(marked, true), same = try words(marked, false)
        let notKnown = try words(marked, nil), neverKnown = try words(unmarked, nil)
        #expect(changed != nil && notKnown != nil && changed != notKnown)
        #expect(same == nil && neverKnown == nil)
    }

    /// Whoever set it aside had more time left.
    @Test func whatCameBackSaysAtWhichShareItWasSetAside() async {
        let key = FoundThings.nearLimit("orders"), rise = LimitRise(then: 52, now: 91)
        let back = FoundThings.answered(key, "Enough for years", setAside: true, rise: rise)
        let model = await loaded(FoundThings.report([back]))
        #expect(model.counts[.open] == 1 && model.counts[.setAside] == nil)
        let then = 0.52.formatted(.percent), now = 0.91.formatted(.percent)
        #expect(FindingsText.knownChange(back.answer) == "Set aside at \(then) of the limit, now \(now)")
        #expect(FindingsText.change(back.answer, of: key) == FindingsText.knownChange(back.answer))
        #expect(FindingsText.keep(back) == "Set Aside Again" && FindingsText.remove(back) == "Delete…")

        func words(setAside: Bool, isChanged: Bool? = false, _ rise: LimitRise) -> String? {
            FindingsText.knownChange(FoundThings.answered(key, "In May", setAside: setAside, isChanged: isChanged, rise: rise).answer)
        }
        let unknown = LimitRise(then: nil, now: 91), other = LimitRise(then: 52, now: 91, isOfAnotherLimit: true)
        #expect(words(setAside: true, isChanged: nil, unknown) == "Set aside earlier, now \(now) of the limit is used")
        #expect(words(setAside: true, isChanged: true, other) == "Set aside when the type or the limit was different")
        #expect(words(setAside: false, rise) == "Answered at \(then) of the limit, now \(now)")
        #expect(words(setAside: false, isChanged: nil, unknown) == "Answered earlier, now \(now) of the limit is used")
        #expect(words(setAside: false, isChanged: true, other) == "The structure has changed since then")
        #expect(FindingsText.keep(FoundThings.answered(key, "In May", rise: rise)) == "Keep This Answer")
        // An answer that still holds says nothing on a closed row.
        #expect(FindingsText.knownChange(FoundThings.answered(key, "In May", isChanged: nil).answer) == nil)
    }

    /// The finding is set aside here as well, by a dismissal without a reason.
    @Test(arguments: [true, false])
    func aTextFromElsewhereIsKeptAsWhatItIs(setAside: Bool) throws {
        let finding = FoundThings.withoutKey("logs")
        var record = try #require(FoundThings.answered(finding, "Only a log", setAside: setAside).answer).entry.record(of: UUID())
        record.place = "there"
        let answer = FindingAnswer(entry: SchemaAnnotation(record, now: "here"), status: .suggested)
        let item = FindingsReport.Item(finding: finding, answer: answer, dismissedBefore: FoundThings.day)
        #expect(answer.isFromElsewhere && item.state == .setAside)
        #expect(FindingsText.keep(item) == (setAside ? "Set Aside Again" : "Keep This Answer"))
    }

    @Test func theFieldSaysWhatSavingDoes() {
        func effects(_ item: FindingsReport.Item, setsAside: Bool) -> [String] {
            FindingsText.effects(of: FindingAnswerEditor.Draft([item], setsAside: setsAside))
        }
        let key = FoundThings.withoutKey("logs"), open = FindingsReport.Item(finding: key)
        // The two are typed at the same place, and neither the title nor the
        // button is that of the other.
        let answer = FindingAnswerEditor.Draft([open], setsAside: false), reason = FindingAnswerEditor.Draft([open], setsAside: true)
        #expect(FindingsText.fieldTitle(of: answer) == "Answer" && FindingsText.save(answer) == "Save")
        #expect(FindingsText.fieldTitle(of: reason) == "Why nothing needs to be done" && FindingsText.save(reason) == "Set Aside")
        let several = FindingAnswerEditor.Draft([open, FindingsReport.Item(finding: FoundThings.withoutKey("events"))], setsAside: true)
        #expect(FindingsText.effects(of: several).first == "The reason is kept with each of these findings: 2")
        #expect(effects(open, setsAside: false).isEmpty && effects(open, setsAside: true).count == 1)
        let answered = FoundThings.answered(key, "Only a log"), aside = FoundThings.answered(key, "Only a log", setAside: true)
        #expect(effects(answered, setsAside: false).isEmpty)
        #expect(effects(answered, setsAside: true).first == "This takes the place of the answer.")
        #expect(effects(aside, setsAside: false) == ["This takes the place of the reason."])
        for (share, next) in [(0.52, 0.75), (0.8, 0.9)] {
            let item = FindingsReport.Item(finding: FoundThings.nearLimit("orders", share: share))
            let words = "It opens again by itself once \(next.formatted(.percent)) of the limit is used."
            #expect(effects(item, setsAside: true).last == words)
        }
        #expect(effects(FindingsReport.Item(finding: FoundThings.nearLimit("orders", share: 0.91)), setsAside: true).count == 1)
    }

    // MARK: Reading

    /// The search for relationships takes long in a large schema.
    @Test func theOtherFindingsComeFirst() async {
        let model = FindingsModel(), key = FoundThings.withoutKey("a"), likely = FoundThings.likely("orders", "customer", to: "customers")
        var seen: [Int] = []
        await model.load { isWhole in
            seen.append(model.report?.items.count ?? -1)
            return isWhole
                ? FoundThings.report([key, likely])
                : FoundThings.report([FindingsReport.Item(finding: key)], pending: [.likelyRelationship])
        }
        #expect(seen == [-1, 1])
        #expect(model.report?.items.count == 2)
        #expect(!model.isLoading)
        // The next reading does not make the list shorter for a while.
        await model.load { isWhole in
            seen.append(model.report?.items.count ?? -1)
            return isWhole
                ? FoundThings.report([Finding]())
                : FoundThings.report([FindingsReport.Item](), pending: [.likelyRelationship])
        }
        #expect(seen == [-1, 1, 2, 2])
        #expect(model.report?.items.isEmpty == true)
    }

    @Test func aFailureKeepsWhatIsThere() async {
        let model = await loaded(FoundThings.report([FoundThings.withoutKey("a")]))
        model.setOpen(.check(.noPrimaryKey), true)
        await model.load { _ in throw Refused() }
        // The database of the person is not what is locked.
        #expect(model.failure == "BerryDB could not read its own database: the store is locked")
        #expect(rows(model) == [.finding(FoundThings.withoutKey("a").id)])
        // One that was called off says nothing about the store.
        await model.load { _ in throw CancellationError() }
        #expect(model.failure?.contains("the store is locked") == true)
        // What was open stays open.
        await model.load { _ in FoundThings.report([FoundThings.withoutKey("a"), FoundThings.withoutKey("b")]) }
        #expect(model.failure == nil)
        #expect(rows(model).count == 3)
        model.reset()
        #expect(model.report == nil && !model.hasLoaded)
        #expect(model.sections.isEmpty)
        #expect(!model.isOpen(.check(.noPrimaryKey)))
    }

    /// Holds an answer back until it is let go.
    @MainActor
    private final class Held<Value: Sendable> {
        private var waiting: CheckedContinuation<Value, Never>?

        func answer() async -> Value { await withCheckedContinuation { waiting = $0 } }

        func letGo(_ value: Value) async {
            while waiting == nil { await Task.yield() }
            waiting?.resume(returning: value)
            waiting = nil
        }
    }

    /// The window can show another connection by then.
    @Test func anAnswerForTheConnectionBeforeIsDropped() async {
        let model = await loaded(FoundThings.report([FoundThings.withoutKey("a")])), queries = Held<InsightsReport>()
        let reports = Held<FindingsReport?>()
        let first = Task { await model.loadQueries { await queries.answer() } }
        let second = Task { await model.load { _ in await reports.answer() } }
        while !model.isLoading || !model.isLoadingQueries { await Task.yield() }
        model.reset()
        #expect(!model.isLoading && !model.isLoadingQueries)
        await model.load { _ in FoundThings.report([FoundThings.withoutKey("b")]) }

        await queries.letGo(Self.queries([FoundThings.query], read: 1, of: 1))
        await reports.letGo(nil)
        await first.value
        await second.value
        #expect(model.queries == nil)
        #expect(model.report?.items.map { $0.finding.table.name } == ["b"])
    }

    @Test func theReadingThatBeganLastCounts() async {
        let model = FindingsModel(), earlier = Held<InsightsReport>()
        let reading = Task { await model.loadQueries { await earlier.answer() } }
        while !model.isLoadingQueries { await Task.yield() }
        await model.loadQueries { Self.queries([], read: 5, of: 5) }
        #expect(!model.isLoadingQueries)
        await earlier.letGo(Self.queries([FoundThings.query], read: 1, of: 1))
        await reading.value
        #expect(model.queries?.queriesRead == 5)
    }

    @Test func nothingToCheckIsNoEmptyReport() async {
        let model = await loaded(nil)
        #expect(model.hasLoaded && model.report == nil && model.failure == nil)
    }

    /// The page of a table leads to its findings, and a link to one of them.
    @Test func theFindingsOfOneTableAreShown() async {
        let circle = FoundThings.circle(["bills", "orders"]), alike = FoundThings.withoutKey("orders_archive")
        let model = await loaded(FoundThings.report([FoundThings.withoutKey("orders"), alike, circle, FoundThings.withoutKey("bills")]))
        model.filter = .answered
        model.show(table: FoundThings.table("orders"))
        #expect(model.filter == .open && model.search == "shop.orders")
        #expect(rows(model).contains(.finding(FoundThings.withoutKey("orders").id)) && rows(model).contains(.finding(circle.id)))
        #expect(!rows(model).contains(.finding(alike.id)))
        // What a person types is looked for in every name.
        model.search = "orders"
        #expect(rows(model).contains(.finding(alike.id)))
        model.search = "shop.orders"
        #expect(rows(model).contains(.finding(alike.id)))

        #expect(model.show(finding: alike.id))
        #expect(model.search.isEmpty && model.selection == .finding(alike.id) && model.isOpen(.finding(alike.id)))
        #expect(!model.show(finding: FoundThings.withoutKey("gone").id))
    }

    @Test func aLinkFindsAnAnsweredFindingBehindTheFirstRows() async {
        let last = FoundThings.withoutKey("z")
        let items = Self.many.map { FoundThings.answered($0, "Known") } + [FoundThings.answered(last, "Known")]
        let model = await loaded(FoundThings.report(items))
        #expect(model.show(finding: last.id))
        #expect(model.filter == .answered && model.selection == .finding(last.id))
        // It is not among the open ones that the assistant is given.
        #expect(model.forAssistant.findings.isEmpty && model.forAssistant.selected == nil)
        #expect(model.forAssistant.answered == items.count)
    }

    // MARK: Recent queries

    @Test func aRecentQueryIsFoundAndDismissed() async {
        let model = await loaded(FoundThings.report([FoundThings.withoutKey("a")])), query = FoundThings.query
        #expect(model.forAssistant.isLoading && !model.forAssistant.isEmpty)
        #expect(!model.show(query: query.place))
        await model.loadQueries { Self.queries([query], read: 3, of: 3) }
        model.filter = .answered
        #expect(model.show(query: query.place))
        #expect(model.filter == .open && model.isOpen(.queries))
        #expect(model.forAssistant.selected == .query(query))
        #expect(!model.forAssistant.isLoading)
        model.dismissQuery(query.id)
        #expect(model.queries?.insights.isEmpty == true && model.queries?.queriesRead == 3)
        #expect(model.selection == nil && !model.show(query: query.place))
    }

    @Test func aHiddenQueryComesBackToItsPlace() async {
        let model = await loaded(FoundThings.report([FoundThings.withoutKey("a")])), query = FoundThings.query
        let info = Insight(id: "query.sort.a", severity: .info, category: .query, title: "Sort", detail: "")
        await model.loadQueries { Self.queries([query, info], read: 3, of: 3) }
        model.dismissQuery(query.id)
        #expect(model.hiddenQuery == query && model.queries?.insights == [info])
        model.bringBackQuery()
        #expect(model.queries?.insights == [query, info] && model.queries?.queriesRead == 3)
        #expect(model.hiddenQuery == nil && model.selection == .query(query.place))

        // Its record belongs to the connection before.
        model.dismissQuery(info.id)
        model.reset()
        #expect(model.hiddenQuery == nil)
        model.bringBackQuery()
        #expect(model.queries == nil)
        // One that is not listed leaves nothing to undo.
        model.dismissQuery("query.gone")
        #expect(model.hiddenQuery == nil)
    }

    private static func queries(_ insights: [Insight], read: Int, of all: Int, _ skipped: ProbeSkipReason? = nil) -> InsightsReport {
        InsightsReport(insights: insights, workloadSkipped: skipped, queries: all, queriesRead: read)
    }

    /// Without a plan that was read there is no number of findings.
    @Test func noFindingsAreCountedInQueriesThatNobodyLookedAt() {
        let none = FindingsText.queries(Self.queries([], read: 0, of: 0)), tried = FindingsText.queries(Self.queries([], read: 0, of: 4))
        let skipped = FindingsText.queries(Self.queries([], read: 0, of: 4, .sessionHoldsHiddenState))
        for text in [FindingsText.queries(nil), none, tried, skipped] { #expect(!text.contains("Findings:"), "\(text)") }
        #expect(tried.contains("4") && skipped.contains("transaction") && Set([none, tried, skipped]).count == 3)

        let all = Self.queries([], read: 12, of: 12), part = Self.queries([FoundThings.query], read: 3, of: 12, .sideConnectionUnavailable)
        #expect(FindingsText.queries(all) == "Recent queries looked at: 12. Findings: 0" && FindingsText.queriesLeft(all) == nil)
        #expect(FindingsText.queries(part) == "Recent queries looked at: 3 of 12. Findings: 1")
        #expect(FindingsText.queriesLeft(part)?.contains("no separate connection") == true)
        // Its reason stands in the line itself.
        #expect(FindingsText.queriesLeft(Self.queries([], read: 0, of: 4, .production)) == nil)
    }

    // MARK: Tables

    @Test func aFindingAboutAColumnOpensItsTableThere() {
        var opened: [String] = []
        @MainActor func open(_ finding: Finding, atColumns: Bool = true) {
            FindingTableButtons(
                item: FindingsReport.Item(finding: finding), onReveal: { opened.append($0.name) },
                onRevealColumn: atColumns ? { opened.append("\($0.name).\($1)") } : nil, onOpenSQL: { _ in }
            ).openTable()
        }
        open(FoundThings.nearLimit("orders"))
        open(FoundThings.withoutKey("logs"))
        open(FoundThings.repeated("orders_note", of: "orders", by: "orders_note_day"))
        open(FoundThings.nearLimit("orders"), atColumns: false)
        #expect(opened == ["orders.id", "logs", "orders", "orders"])
    }

    // MARK: Room

    /// In the narrowest list that a pane can have.
    @Test func aLongNameTakesMoreLinesAndNotMoreWidth() {
        let finding = FoundThings.repeated("ix_" + FoundThings.longName, of: FoundThings.longName, by: "iy_" + FoundThings.longName)
        let item = FoundThings.answered(finding, "Giữ lại cho báo cáo cuối năm của phòng kế toán")
        let heading = FindingRow(item: item, schema: FoundThings.longName, isOpen: true, toggle: {})
        let detail = FindingDetail(item: item, model: FindingsModel(), onReveal: { _ in }, onOpenSQL: { _ in }, onRemove: {})
        func fits(_ line: some View) {
            let host = NSHostingController(rootView: line)
            let narrow = host.sizeThatFits(in: CGSize(width: 280, height: 10_000)), wide = host.sizeThatFits(in: CGSize(width: 900, height: 10_000))
            #expect(narrow.width <= 280, "\(narrow)")
            #expect(narrow.height > wide.height, "\(narrow) \(wide)")
        }
        fits(heading)
        fits(detail)
    }
}
