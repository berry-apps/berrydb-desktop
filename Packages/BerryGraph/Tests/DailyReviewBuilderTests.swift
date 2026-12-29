import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph

@Suite("Daily Review Builder")
struct DailyReviewBuilderTests {
    @Test func isDueWhenLastGeneratedAtIsNil() {
        let now = Date()
        #expect(DailyReviewBuilder.isDue(lastGeneratedAt: nil, now: now))
    }

    @Test func isDueIsFalseWhenLessThanMinimumInterval() {
        let last = Date(timeIntervalSince1970: 10_000)
        let now = Date(timeIntervalSince1970: 10_000 + 19 * 3600)
        #expect(!DailyReviewBuilder.isDue(lastGeneratedAt: last, now: now))
    }

    @Test func isDueIsTrueWhenAtOrPastMinimumInterval() {
        let last = Date(timeIntervalSince1970: 10_000)
        let exactly20h = Date(timeIntervalSince1970: 10_000 + 20 * 3600)
        let past20h = Date(timeIntervalSince1970: 10_000 + 21 * 3600)

        #expect(DailyReviewBuilder.isDue(lastGeneratedAt: last, now: exactly20h))
        #expect(DailyReviewBuilder.isDue(lastGeneratedAt: last, now: past20h))
    }

    private func item(
        _ detail: Finding.Detail, _ table: String, answer: SchemaAnnotation.State? = nil, dismissedBefore: Date? = nil
    ) -> FindingsReport.Item {
        let place = Annotated.place(table)
        let finding = Finding(place: place, detail: detail, evidence: Evidence(count: .exact, source: .catalog))
        let entries = answer.map { [Annotated.answer("Asked Berta on Monday", to: finding.check, at: place, state: $0)] } ?? []
        return FindingsReport.Item(
            finding: finding, answer: FindingAnswers(entries, engine: .postgres, collation: nil).answer(to: finding),
            dismissedBefore: dismissedBefore
        )
    }

    private func report(_ items: FindingsReport.Item...) -> FindingsReport {
        FindingsReport(items: items, ran: items.map(\.finding.check), schemaReadAt: Annotated.now)
    }

    private static let withoutKey = Finding.Detail.noPrimaryKey(uniqueKey: nil, isEveryColumnNullable: false)

    @Test func countsAreThoseOfTheOpenFindings() {
        let report = report(
            item(.indexBroken(holdsRows: false), "a"), item(Self.withoutKey, "b"), item(Self.withoutKey, "c", answer: .confirmed),
            item(Self.withoutKey, "d", answer: .dismissed), item(Self.withoutKey, "e", answer: .suggested),
            item(Self.withoutKey, "f", dismissedBefore: Annotated.now), item(.upkeepBehind(SchemaTableHealth(deadRows: 90_000)), "g")
        )
        let summary = DailyReviewBuilder.summarize(report)
        #expect(summary.criticalCount == 1 && summary.warningCount == 2 && summary.infoCount == 1)
        #expect(summary.topInsightTitles.count == 4 && summary.topInsightTitles[1].contains("b") && summary.workloadSkipped == nil)
    }

    /// What a person wrote, and who, stays on this Mac.
    @Test func reviewNamesNoAnswer() {
        let states: [SchemaAnnotation.State] = [.confirmed, .dismissed, .suggested]
        let items = states.map { item(Self.withoutKey, $0.rawValue, answer: $0) }
        let text = DailyReviewBuilder.encode(DailyReviewBuilder.summarize(report(items[0], items[1], items[2])))
        #expect(!text.contains("Berta") && !text.contains("\"An\"") && !text.contains("confirmed") && !text.contains("dismissed"))
    }

    @Test func plansCountWithTheFindingsOfTheirSeverity() {
        let queries = [Insight.Severity.critical, .warning, .warning, .info].enumerated().map { place, severity in
            Insight(id: "\(place)", severity: severity, category: .query, title: "Plan \(place)", detail: "")
        }
        let summary = DailyReviewBuilder.summarize(report(item(Self.withoutKey, "a")), queries: queries, workloadSkipped: .production)
        #expect(summary.criticalCount == 1 && summary.warningCount == 3 && summary.infoCount == 1)
        let titles = summary.topInsightTitles
        #expect(titles.first == "Plan 0" && Array(titles.dropFirst(2)) == ["Plan 1", "Plan 2", "Plan 3"])
        #expect(summary.workloadSkipped == .production)
    }

    @Test func titlesAreAtMostFive() {
        let items = (1...7).map { item(Self.withoutKey, "table\($0)") }
        let summary = DailyReviewBuilder.summarize(FindingsReport(items: items, ran: [.noPrimaryKey], schemaReadAt: Annotated.now))
        #expect(summary.warningCount == 7 && summary.topInsightTitles.count == 5)
    }

    /// 0 is no result of a check that did not run.
    @Test func checksWithoutAResultAreNamed() throws {
        let gaps = [
            FindingGap(check: .keyNearLimit, reason: .notGiven), FindingGap(check: .indexIdle, reason: .notGiven, tables: 3),
            // Nobody can do anything about this one.
            FindingGap(check: .oldTransactionIDs, reason: .engineHasNone),
        ]
        let checks = Finding.Check.Known.allCases.map { Finding.Check($0) }
        let report = FindingsReport(
            items: [], ran: checks.filter { $0 != .keyNearLimit && $0 != .oldTransactionIDs }, gaps: gaps, schemaReadAt: Annotated.now, seesEverything: false,
            schemas: ["shop"]
        )
        let summary = DailyReviewBuilder.summarize(report)
        #expect(summary.criticalCount == 0 && summary.checksNotRun == [.keyNearLimit] && summary.checksRunInPart == [.indexIdle])
        #expect(summary.seesEverything == false && summary.schemas == ["shop"])
        #expect(DailyReviewBuilder.decode(DailyReviewBuilder.encode(summary)) == summary)
        let whole = DailyReviewBuilder.summarize(FindingsReport(items: [], ran: checks, schemaReadAt: Annotated.now))
        #expect(whole.checksNotRun == [] && whole.checksRunInPart == [])
    }

    /// Nobody asked for the values of a column, so that is no check that is
    /// missing.
    @Test func columnsThatNobodyCountedAreNotNamed() throws {
        let orders = Compared.table("orders", [Compared.column("id", key: true), Compared.column("note", "text", nullable: true)])
        func summary(_ numbers: [TableRef: [Measurements.Kept]]) throws -> DailyReviewSummary {
            DailyReviewBuilder.summarize(try FindingsReport.once(
                Compared.snapshot(.sqlite, [orders]), StatsReading(), answers: [], measurements: numbers, dialect: nil
            ))
        }
        let before = try summary([:])
        #expect(before.warningCount == 0 && before.checksNotRun == [] && before.checksRunInPart == [])

        let evidence = Evidence(count: .exact, source: .query, readAt: Annotated.now, rowsRead: 12)
        let number = ReadingResult.Number(measure: .filled("note"), value: 0, evidence: evidence)
        let after = try summary([
            TableRef(database: "public", name: "orders"): [Measurements.Kept(number: number, tableMark: Measurements.mark(of: orders))],
        ])
        #expect(after.warningCount == 1 && after.checksNotRun == [] && after.checksRunInPart == [])
        #expect(after.topInsightTitles == ["No value was found in orders.note"])
    }

    /// Its counts were of other things.
    @Test func digestThatNamesNoChecksIsDue() {
        func current(_ summary: String, after hours: Double) -> DailyReviewSummary? {
            let record = DailyReviewRecord(profileID: UUID(), generatedAt: Annotated.now, summaryJSON: summary, place: "a")
            return DailyReviewBuilder.current(record, now: Annotated.now + hours * 3_600)
        }
        let old = #"{"criticalCount":0,"infoCount":3,"topInsightTitles":[],"warningCount":1}"#
        let new = DailyReviewBuilder.encode(DailyReviewBuilder.summarize(report()))
        #expect(current(old, after: 1) == nil)
        #expect(current(new, after: 1) != nil)
        #expect(current(new, after: 20) == nil)
    }

    /// An earlier version stored it, and the assistant reads these names.
    @Test func dailyReviewKeepsItsFields() throws {
        let stored = """
            {"criticalCount":0,"infoCount":3,"topInsightTitles":["Table logs has no primary key"],"warningCount":1,"workloadSkipped":"production"}
            """
        let summary = try #require(DailyReviewBuilder.decode(stored))
        #expect(summary.warningCount == 1 && summary.infoCount == 3 && summary.workloadSkipped == .production)
        let written = try JSONSerialization.jsonObject(with: Data(DailyReviewBuilder.encode(summary).utf8)) as? [String: Any]
        #expect(written?.keys.sorted() == ["criticalCount", "infoCount", "topInsightTitles", "warningCount", "workloadSkipped"])
    }

    @Test func encodeAndDecodeRoundTrips() {
        let summary = DailyReviewSummary(
            criticalCount: 2,
            warningCount: 3,
            infoCount: 5,
            topInsightTitles: ["Title A", "Title B"]
        )

        let encoded = DailyReviewBuilder.encode(summary)
        let decoded = DailyReviewBuilder.decode(encoded)

        #expect(decoded == summary)
    }

    /// A digest stored before the skip reason existed has no such key.
    @Test func decodesSummaryWithoutSkipReason() throws {
        let stored = #"{"criticalCount":1,"warningCount":0,"infoCount":2,"topInsightTitles":["Missing primary key"]}"#
        let summary = try #require(DailyReviewBuilder.decode(stored))
        #expect(summary.criticalCount == 1)
        #expect(summary.topInsightTitles == ["Missing primary key"])
        #expect(summary.workloadSkipped == nil)
    }

    @Test func roundTripsTheSkipReason() throws {
        let summary = DailyReviewBuilder.summarize(report(), workloadSkipped: .production)
        let decoded = try #require(DailyReviewBuilder.decode(DailyReviewBuilder.encode(summary)))
        #expect(decoded.workloadSkipped == .production)
    }
}
