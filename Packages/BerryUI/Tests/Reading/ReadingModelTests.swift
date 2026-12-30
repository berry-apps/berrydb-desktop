import AppKit
import BerryCredentials
import BerryDriverKit
import BerryDriverTestKit
import BerryGraph
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("Reading of a table")
struct ReadingModelTests {
    private typealias Stand = ReadingStand

    /// A model that knows what the reading takes.
    private func loaded(_ stand: ReadingStand, _ measures: [ReadingMeasure] = [.rows]) async -> ReadingModel {
        let model = stand.model(measures)
        model.load()
        await model.settle()
        return model
    }

    // MARK: Before

    @Test func nothingIsReadBeforeAClick() async {
        let stand = Stand(), model = await loaded(stand)
        #expect(model.way == .parts && model.canStart)
        #expect(stand.runs.isEmpty && stand.questions.isEmpty)
        #expect(!model.isRunning && model.result == nil)
        model.start()
        #expect(model.isRunning && stand.runs.count == 1)
    }

    /// What can only be read whole can take any time.
    @Test func aPersonChoosesWhereThereIsNoUsualWay() async {
        let stand = Stand()
        stand.cost = .success(Stand.cost(usual: nil))
        let model = await loaded(stand)
        #expect(model.way == nil && !model.canStart)
        model.start()
        #expect(stand.runs.isEmpty)
        model.way = .whole
        #expect(model.canStart)
        #expect(model.limits == .usual(for: .whole, driver: .postgres, isProduction: false))
    }

    /// Where there is nothing to choose, only the click is left.
    @Test func theOnlyWayNeedsNoChoice() async {
        let stand = Stand()
        stand.cost = .success(Stand.onlyWhole())
        let model = await loaded(stand)
        #expect(model.way == .whole && model.canStart)
        #expect(stand.runs.isEmpty)
    }

    @Test func withoutAnOfferNothingCanStart() async {
        let stand = Stand(), sample = ReadingWay.sample(rows: 50_000)
        stand.cost = .success(Stand.cost(offers: [], notOffered: [sample: .runsView, .parts: .runsView, .whole: .groupsWholeColumn], usual: nil))
        let model = await loaded(stand, [.values("status", atMost: 10)])
        #expect(model.offers.isEmpty && !model.canStart)
        #expect(ReadingText.notOffered(Stand.cost(offers: [], notOffered: [.parts: .noKey]), countsOnly: false).count == 1)
    }

    /// A sample does not tell how many rows there are.
    @Test func aCountAloneOffersNoSample() async {
        let stand = Stand()
        let count = await loaded(stand), other = await loaded(stand, [.rows, .filled("email")])
        #expect(count.offers.map(\.way) == [.parts, .whole])
        #expect(other.offers.map(\.way) == [.sample(rows: 50_000), .parts, .whole])
    }

    @Test func aReadingInProgressIsNamed() async {
        let stand = Stand()
        stand.cost = .failure(SideConnectionInUse())
        let model = await loaded(stand)
        #expect(model.problem?.hasPrefix("Another reading of this connection is going on.") == true)
        #expect(model.cost == nil && !model.canStart)
        stand.cost = .success(Stand.cost())
        model.load()
        await model.settle()
        #expect(model.problem == nil && model.canStart)
        #expect(ReadingText.problem(SideReadTimedOut()) == "The server did not answer in time.")
    }

    /// A server can take another connection later, and a database in memory
    /// never has a second one.
    @Test(arguments: [false, true])
    func withoutAConnectionAQueryTabCounts(isPrivate: Bool) async {
        let stand = Stand()
        stand.isPrivate = isPrivate
        stand.cost = .failure(SidePlanRefused.noConnection)
        let model = await loaded(stand)
        #expect(model.problem != nil && model.canTryAgain == !isPrivate)
        model.openStatement?()
        #expect(stand.openedStatements == 1)
        // The statement counts, and nothing else.
        let other = await loaded(stand, [.rows, .filled("email")])
        #expect(other.openStatement == nil)
        stand.cost = .failure(SideConnectionInUse())
        let busy = await loaded(stand)
        #expect(busy.openStatement == nil && busy.canTryAgain)
    }

    /// A reason that stands on the screen already is not said again.
    @Test func aReasonIsSaidOnce() {
        let sample = ReadingWay.sample(rows: 50_000)
        let view = Stand.cost(offers: [.init(way: .whole, notes: [.runsView])], notOffered: [sample: .runsView, .parts: .runsView], usual: nil)
        #expect(ReadingText.notOffered(view, countsOnly: true).count == 1)
        #expect(ReadingText.notOffered(view, countsOnly: true, besides: [.runsView]).isEmpty)
        #expect(ReadingText.notOffered(Stand.cost(), countsOnly: true).isEmpty)
    }

    // MARK: Production

    @Test func productionAsksWithNameAndSize() async throws {
        let stand = Stand()
        (stand.isProduction, stand.agrees) = (true, false)
        let model = await loaded(stand)
        #expect(model.way == nil)
        model.way = .parts
        model.start()
        await model.settle()
        #expect(stand.runs.isEmpty && !model.isRunning)
        let question = try #require(stand.questions.first), alert = question.makeAlert()
        #expect(alert.messageText == "Count the rows of “orders” in production?")
        let text = alert.informativeText, rows = Int64(1_284_000).formatted()
        for part in ["db.example.com", "256 MB", "about \(rows) rows", "In parts", "at the latest"] {
            #expect(text.contains(part), "\(part) is not in: \(text)")
        }
        stand.agrees = true
        model.start()
        try await until { await stand.runs.count == 1 }
        #expect(stand.questions.count == 2)
    }

    /// Return is pressed out of habit, and no box turns the question off.
    @Test func cancelIsTheDefaultOnProduction() async throws {
        let stand = Stand()
        (stand.isProduction, stand.agrees) = (true, false)
        let model = await loaded(stand)
        model.way = .whole
        model.start()
        await model.settle()
        let alert = try #require(stand.questions.first).makeAlert()
        #expect(alert.buttons.map(\.title) == ["Count", "Cancel"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["", "\r"])
        #expect(!alert.showsSuppressionButton)
    }

    /// The mark can come while the panel is open.
    @Test func aReadingOfProductionRests() async throws {
        let stand = Stand(), model = await loaded(stand)
        model.limits.rests = false
        stand.isProduction = true
        model.start()
        try await until { await stand.runs.count == 1 }
        #expect(stand.questions.first?.limits.rests == true)
        #expect(stand.runs.first?.limits.rests == true)
    }

    /// Hosted libSQL can charge for each row.
    @Test func aServerThatChargesIsAskedAbout() async throws {
        let stand = Stand()
        stand.cost = .success(Stand.cost(offers: [.init(way: .parts, rows: 10, notes: [.costsMoney])], asksFirst: true))
        let model = await loaded(stand)
        model.start()
        try await until { await stand.runs.count == 1 }
        let question = try #require(stand.questions.first)
        #expect(question.makeAlert().messageText == "Count the rows of “orders”?")
        #expect(question.lines.contains("The provider can charge for every row that is read."))
    }

    @Test(arguments: [(Evidence.Reason.stopped, 1), (.connectionLost, 2)])
    func goingOnAsksAgainOnlyOnANewConnection(reason: Evidence.Reason, questions: Int) async throws {
        let stand = Stand()
        stand.isProduction = true
        let model = await loaded(stand)
        model.way = .parts
        model.start()
        try await until { await stand.runs.count == 1 }
        stand.give(Stand.result(rows: 400_000, .early(reason), canGoOn: true))
        await model.settle()
        #expect(model.canGoOn)
        model.goOn()
        try await until { await stand.runs.count == 2 }
        #expect(stand.runs.last?.mark != nil)
        #expect(stand.questions.count == questions)
    }

    // MARK: When none may begin

    @Test func withoutLeaveNothingBegins() async throws {
        let stand = Stand(), model = await loaded(stand)
        model.mayBegin = { false }
        #expect(model.isChoosing && !model.canStart)
        model.start()
        await model.settle()
        #expect(stand.runs.isEmpty && !model.isRunning)
        model.mayBegin = { true }
        #expect(model.canStart)
        model.start()
        try await until { await stand.runs.count == 1 }
    }

    @Test func anAnswerThatComesTooLateBeginsNothing() async throws {
        let stand = Stand()
        stand.isProduction = true
        let model = await loaded(stand)
        model.way = .parts
        // It changes while the question is open.
        model.mayBegin = { stand.questions.isEmpty }
        model.start()
        await model.settle()
        #expect(stand.questions.count == 1 && stand.runs.isEmpty && !model.isRunning && !model.canStart)
    }

    /// The reading that somebody agreed to did not begin.
    @Test func aLateAnswerDoesNotCountForTheNextReading() async throws {
        let stand = Stand(), model = await loaded(stand)
        model.start()
        try await until { await stand.runs.count == 1 }
        stand.give(Stand.result(rows: 400_000, .early(.stopped), canGoOn: true))
        await model.settle()
        // The mark of production has come since.
        stand.isProduction = true
        model.mayBegin = { stand.questions.isEmpty }
        model.goOn()
        await model.settle()
        #expect(stand.questions.count == 1 && stand.runs.count == 1)
        model.mayBegin = { true }
        model.goOn()
        try await until { await stand.runs.count == 2 }
        #expect(stand.questions.count == 2)
    }

    @Test func aReadingThatBeganGoesOnAndKeepsItsResult() async throws {
        let stand = Stand()
        stand.whenPaused = Stand.result(rows: 400_000, .early(.stopped), canGoOn: true)
        let model = await loaded(stand)
        model.start()
        model.mayBegin = { false }
        stand.give(Stand.result(rows: 100_000))
        try await until { await model.result?.rowsRead == 100_000 }
        #expect(model.isRunning && model.canPause && stand.pauses == 0)
        model.pause()
        await model.settle()
        #expect(!model.isRunning && model.isPaused && !model.canGoOn && stand.kept.count == 1)
        model.goOn()
        model.startOver()
        await model.settle()
        #expect(model.result?.rowsRead == 400_000 && model.cost != nil && stand.runs.count == 1)

        // The place to go on from is still there.
        model.mayBegin = { true }
        #expect(model.canGoOn)
        model.goOn()
        try await until { await stand.runs.count == 2 }
        #expect(stand.runs.last?.mark != nil)
    }

    // MARK: Meanwhile

    @Test func aPausedCountSaysAtLeast() async throws {
        let stand = Stand()
        stand.whenPaused = Stand.result(rows: 400_000, .early(.stopped), canGoOn: true)
        let model = await loaded(stand)
        var ends: [ReadingResult] = []
        model.onEnd = { result, _, _ in ends.append(result) }
        model.start()
        model.pause()
        await model.settle()
        let result = try #require(model.result), number = try #require(result.number(.rows)), value = try #require(number.value)
        #expect(ReadingText.value(of: number.evidence, value) == "At least \(Int64(400_000).formatted()) rows")
        #expect(ReadingText.end(of: result, isPaused: model.canGoOn) == "Paused")
        #expect(model.canGoOn && !model.isRunning)
        #expect(ends.count == 1 && stand.kept.count == 1)
    }

    /// What was read stays, and there is no way back into it.
    @Test func aStoppedCountDoesNotGoOn() async throws {
        let stand = Stand()
        stand.whenPaused = Stand.result(rows: 400_000, .early(.stopped), canGoOn: true)
        let model = await loaded(stand)
        model.start()
        model.stop()
        #expect(model.isEnding && !model.canPause)
        await model.settle()
        #expect(!model.canGoOn && stand.pauses == 1)
        let result = try #require(model.result)
        #expect(result.rowsRead == 400_000)
        #expect(ReadingText.end(of: result, isPaused: model.canGoOn) != "Paused")
    }

    /// One statement has no place to go on from.
    @Test func aReadingInOneGoCannotPause() async {
        let stand = Stand(), model = await loaded(stand)
        model.way = .whole
        model.start()
        #expect(!model.canPause)
        model.pause()
        #expect(!model.isEnding && stand.pauses == 0)
        // Nothing is known of it before its end.
        stand.give(Stand.result(rows: 0))
        #expect(model.percent == nil)
    }

    /// The estimate can be too low, or as large as what was read long before
    /// the end.
    @Test func theShareNeverSaysMoreThanIsKnown() async throws {
        let stand = Stand(), model = await loaded(stand)
        model.start()
        for (rows, percent) in [(Int64(642_000), 50), (1_284_000, 99), (1_400_000, nil)] as [(Int64, Int?)] {
            stand.give(Stand.result(rows: rows))
            try await until { await model.result?.rowsRead == rows }
            #expect(model.percent == percent)
        }
        let words = ReadingText.progress(model.result, percent: model.percent)
        #expect(words == "\(Int64(1_400_000).formatted()) rows read")
    }

    /// The limit ends the reading before.
    @Test func aTimeThatTheLimitDoesNotAllowIsNotSaid() {
        let result = Stand.result(rows: 480_000, timeLeft: .seconds(3 * 3_600))
        #expect(ReadingText.progress(result, percent: 10, within: .seconds(86_400)).contains("at this pace"))
        #expect(!ReadingText.progress(result, percent: 10, within: .seconds(600)).contains("at this pace"))
        #expect(!ReadingText.progress(result, percent: 10).contains("at this pace"))
    }

    /// VoiceOver would hear nothing for as long as the reading takes.
    @Test func withoutAnEstimateTheRowsAreSaid() async throws {
        let stand = Stand()
        stand.cost = .success(Stand.cost(rows: nil, bytes: nil))
        let model = await loaded(stand)
        model.start()
        for rows in [10_000, 20_000, 99_999, 100_000, 400_000] as [Int64] { stand.give(Stand.result(rows: rows)) }
        try await until { await model.result?.rowsRead == 400_000 }
        #expect(stand.said == [10_000, 100_000].map { ReadingText.progress(rows: $0) })
    }

    /// The limits count anew, so they are shown and can be changed.
    @Test func goingOnTakesTheLimitsThatWereChosenMeanwhile() async throws {
        let stand = Stand()
        stand.cost = .success(Stand.cost(rows: 98_000_000))
        let model = await loaded(stand)
        #expect(model.endsBeforeTheTable)
        model.start()
        stand.give(Stand.result(rows: 10_000_000, .rowLimit, canGoOn: true))
        await model.settle()
        #expect(model.canGoOn && model.endsBeforeTheTable)
        model.limits.mostRows = nil
        model.limits.run = ReadingChoice.noLimit
        #expect(!model.endsBeforeTheTable)
        model.goOn()
        #expect(stand.runs.count == 2)
        #expect(stand.runs.last?.limits.mostRows == nil && stand.runs.last?.limits.run == ReadingChoice.noLimit)
    }

    /// The columns can take longer than the reading.
    @Test func aStopAfterTheEndTakesNothingAway() async throws {
        let stand = Stand(), (released, release) = AsyncStream.makeStream(of: Void.self)
        stand.columnsWait = Task { for await _ in released {} }
        let model = await loaded(stand)
        model.start()
        stand.give(Stand.result(rows: 400_000, .early(.tookTooLong), canGoOn: true))
        try await until { await model.result?.end != nil }
        #expect(model.isRunning && !model.canPause && !model.canStop)
        model.stop()
        release.finish()
        await model.settle()
        #expect(model.canGoOn && stand.pauses == 0)
    }

    @Test func eachTenthIsSaidOnce() async throws {
        let stand = Stand(), model = await loaded(stand)
        model.start()
        let tenth: Int64 = 128_400
        for rows in [tenth / 2, tenth, tenth + 10, tenth * 3, tenth * 3 + 10] { stand.give(Stand.result(rows: rows)) }
        try await until { await model.result?.rowsRead == tenth * 3 + 10 }
        #expect(stand.said == [10, 30].map { ReadingText.progress(percent: $0) })
        stand.give(Stand.result(rows: 1_300_000, .finished))
        await model.settle()
        #expect(stand.said.last == "Count the rows of “orders”. \(Int64(1_300_000).formatted()) rows")
    }

    // MARK: After

    /// The plan of the second part can show it.
    @Test func aTableThatCannotBeReadInPartsShowsTheOtherWays() async throws {
        let stand = Stand(), model = await loaded(stand)
        model.start()
        stand.give(Stand.result(rows: 10_000, .notInParts(Stand.onlyWhole(.planReadsAll))))
        await model.settle()
        #expect(model.isChoosing && model.way == .whole && !model.canGoOn)
        #expect(stand.runs.count == 1)
        #expect(model.offers.map(\.way) == [.whole])
        let end = try #require(model.result.flatMap { ReadingText.end(of: $0, isPaused: false) })
        #expect(end.contains("a whole table would be read again and again"))
    }

    /// Without the columns nobody could tell later whether they changed.
    @Test func aNumberIsKeptOnlyWithTheColumns() async {
        let stand = Stand()
        stand.columns = nil
        let model = await loaded(stand)
        var ends = 0
        model.onEnd = { _, _, isKept in if !isKept { ends += 1 } }
        model.start()
        stand.give(Stand.result(rows: 12, .finished))
        await model.settle()
        #expect(ends == 1 && stand.kept.isEmpty)
        #expect(model.isKept == false)
    }

    @Test func aNumberThatIsNotStoredIsSaid() async {
        for (isSaved, isStoreWritable) in [(true, true), (true, false), (false, true)] {
            let stand = Stand()
            (stand.isSaved, stand.isStoreWritable) = (isSaved, isStoreWritable)
            let model = await loaded(stand)
            var isKept: Bool?
            model.onEnd = { isKept = $2 }
            model.start()
            #expect(model.isKept == nil)
            stand.give(Stand.result(rows: 12, .finished))
            await model.settle()
            #expect(model.isKept == (isSaved && isStoreWritable) && isKept == model.isKept)
        }
        let stand = Stand(), model = await loaded(stand)
        model.start()
        stand.give(Stand.result(rows: 0, .early(.missingRight("SELECT"))))
        await model.settle()
        #expect(model.isKept == nil && stand.kept.isEmpty)
    }

    /// Rows that can have moved are those of a sample, which tells nothing
    /// about how many the table has.
    @Test func aCountThatBecameASampleIsNotKept() async throws {
        let evidence = Evidence(
            count: .sample, source: .query, readAt: Stand.day, rowsRead: 400_000, sampleKind: .first, reason: .connectionLost
        )
        let result = ReadingResult(
            numbers: [.init(measure: .rows, value: 400_000, evidence: evidence)], values: [:], rowsRead: 400_000, isOver: true,
            mark: Stand.mark, end: .early(.connectionLost)
        )
        for measures in [[.rows], [.rows, .filled("email")]] as [[ReadingMeasure]] {
            let stand = Stand(), model = await loaded(stand, measures)
            model.way = .parts
            model.start()
            stand.give(result)
            await model.settle()
            let isCountAlone = measures.count == 1
            #expect(model.canGoOn && model.isKept == !isCountAlone)
            #expect(stand.kept.isEmpty == isCountAlone)
            let said = try #require(stand.said.last)
            #expect(said.contains(ReadingText.progress(rows: 400_000)))
            #expect(said.contains("the connection was lost"))
        }
    }

    /// Nobody chose a sample for a count.
    @Test func aCountThatBecameASampleIsNotCalledOne() throws {
        var evidence = Evidence(count: .sample, source: .query, readAt: Stand.day, rowsRead: 5, sampleKind: .first, reason: .connectionLost)
        #expect(ObjectOverviewView<EmptyView>.howRead(evidence) == nil)
        evidence.readFrom = Stand.day.addingTimeInterval(-60)
        let times = try #require(ObjectOverviewView<EmptyView>.howRead(evidence))
        #expect(times.hasPrefix("Read in parts from ") && !times.contains("sample"))
        #expect(EvidenceText.note(on: evidence)?.hasSuffix(times) == true)
    }

    /// The question before a step that ends the reading promises only what
    /// comes.
    @Test func theQuestionSaysWhetherTheNumbersStay() async throws {
        func item(_ keepsNumbers: Bool) -> UnsavedWork.Item { .runningReading(of: "orders", keepsNumbers: keepsNumbers) }
        for (isSaved, hasColumns) in [(true, true), (true, false), (false, true)] {
            let stand = Stand(), works = RunningWorkList()
            stand.isSaved = isSaved
            if !hasColumns { stand.columns = nil }
            stand.list = { item, untilOver in works.start(item) { _ in await untilOver() } }
            let model = await loaded(stand)
            model.start()
            // There is none yet.
            #expect(works.items == [item(false)])
            stand.give(Stand.result(rows: 400_000))
            try await until { await model.result != nil }
            let expected = [item(isSaved && hasColumns)]
            try await until { await works.items == expected }
            #expect(model.unsavedItem == works.items.first)
            stand.give(Stand.result(rows: 1_284_000, .finished))
            await model.settle()
            try await until { await works.items.isEmpty }
        }
    }

    /// One statement gives no number before its end.
    @Test func aReadingInOneGoLosesItsNumber() async {
        let stand = Stand(), model = await loaded(stand)
        model.way = .whole
        model.start()
        stand.give(Stand.result(rows: 0))
        #expect(model.unsavedItem == .runningReading(of: "orders", keepsNumbers: false))
    }

    @Test(arguments: [
        (UnsavedWork.Step.closingTabs, true, true), (.disconnecting, true, true), (.quitting, true, true), (.closingTabs, false, false),
        (.deletingConnection("Shop"), true, false), (.resettingSample("Shop"), true, false), (.resetting, true, false),
    ])
    func theQuestionNamesTheNumbers(step: UnsavedWork.Step, keepsNumbers: Bool, isPromised: Bool) {
        let work = UnsavedWork(step: step, items: [.runningReading(of: "orders", keepsNumbers: keepsNumbers)])
        let text = UnsavedWorkAlert.make(for: work).informativeText
        #expect(text.contains("Reading of the rows of “orders”: it stops"))
        #expect(text.contains("the numbers so far are kept") == isPromised)
        #expect(text.contains("no number of it is kept") == !isPromised)
    }

    @Test(arguments: [false, true])
    func closingEndsWhatGoesOn(isRunning: Bool) async throws {
        let stand = Stand(), model = await loaded(stand)
        if isRunning { model.start() }
        model.close()
        // The reader closes its connection itself.
        try await until { await isRunning ? stand.pauses == 1 : stand.isConnectionClosed }
        #expect(stand.isConnectionClosed == !isRunning)
        model.load()
        model.start()
        #expect(stand.runs.count == (isRunning ? 1 : 0))
    }

    // MARK: Words

    @Test func theWordsComeFromTheReading() {
        let orders = TableRef(name: "orders"), key = ParentKey(columns: ["customer_id"], parent: TableRef(name: "customers"), key: ["id"])
        let check = TableReading(table: orders, measures: [.rows, .withoutParent(key)])
        #expect(ReadingText.title(check) == "Look for rows of “orders” without a row in “customers”")
        #expect(ReadingText.action(check) == "Read Rows")
        let profile = TableReading(table: orders, measures: [.rows, .filled("email")])
        #expect(ReadingText.title(profile) == "Read the rows of “orders”")
    }

    @Test func aSizeThatIsNotKnownIsNotSaidToBeZero() {
        let words = ReadingText.size(Stand.cost(rows: nil, bytes: nil))
        #expect(words == "The number of rows is not known.")
        #expect(!words.contains("0"))
    }

    /// A choice that is not in the list would leave the control empty.
    @Test(arguments: [DriverID.sqlite, .libsql, .postgres, .mysql, .sqlserver], [false, true])
    func theUsualLimitsCanBeChosen(driver: DriverID, isProduction: Bool) {
        let parts = ReadingLimits.usual(for: .parts, driver: driver, isProduction: isProduction)
        #expect(ReadingChoice.runs.contains(parts.run))
        #expect(ReadingChoice.statements.contains(ReadingLimits.usual(for: .whole, driver: driver, isProduction: isProduction).wholeStatement))
    }

    @Test func theTimeOfTheStatementFitsIntoThatOfTheReading() {
        var limits = ReadingLimits.usual(for: .whole, driver: .postgres, isProduction: false)
        limits.wholeStatement = .seconds(1_800)
        #expect(limits.statement == .seconds(1_800) && limits.run > limits.statement)
    }
}

/// The numbers on the page of a table.
@MainActor
@Suite("Counted rows of a table")
struct CountedRowsTests {
    private static let day = ObjectSamples.day
    private static let columns = [ObjectSamples.column("id", "bigint", isKey: true)]

    private func count(
        _ rows: Int64, _ count: Evidence.Count = .exact, daysAgo: Double = 0, mark: String? = Measurements.mark(of: columns),
        isStored: Bool = true
    ) -> Measurements.Kept {
        let evidence = Evidence(
            count: count, source: .query, readAt: Self.day.addingTimeInterval(-daysAgo * 86_400), rowsRead: rows,
            reason: count == .exact ? nil : .stopped
        )
        return .init(number: .init(measure: .rows, value: rows, evidence: evidence), tableMark: mark, isStored: isStored)
    }

    private func rows(_ counted: [Measurements.Kept], estimate: Int64? = 1_284_000, now: Date = day) throws -> ObjectFact {
        var stats = ObjectReading<TableStats>()
        let evidence = Evidence(count: .estimate, source: .statistics(.notGiven))
        stats.finish(TableStats(estimatedRowCount: estimate, sizeBytes: nil, engine: nil, comment: nil, rowEvidence: evidence), at: Self.day)
        let facts = ObjectText.facts(
            of: ObjectSamples.object(), on: .postgres, stats, isRead: true, counted: CountedRows.latest(counted, now: now), columns: Self.columns,
            canCount: true, now: now
        )
        return try #require(facts.first)
    }

    @Test func theLastWholeCountIsKeptWithALaterPart() {
        let (old, new) = (count(10, daysAgo: 9), count(20, daysAgo: 2))
        let (before, after) = (count(15, .atLeast, daysAgo: 3), count(18, .atLeast, daysAgo: 1))
        #expect(CountedRows.latest([old, before, new], now: Self.day) == [new])
        #expect(CountedRows.latest([after, old, new, before], now: Self.day) == [new, after])
        #expect(CountedRows.latest([before], now: Self.day) == [before])
        #expect(CountedRows.latest([], now: Self.day).isEmpty)
    }

    @Test func aCountTakesThePlaceOfTheEstimate() throws {
        let found = try rows([count(1_290_412, daysAgo: 3)])
        #expect(found.value == Int64(1_290_412).formatted())
        #expect(found.mark == .measured && found.action == .count)
        // An old number says that it is one.
        #expect(found.readAt == Self.day.addingTimeInterval(-3 * 86_400))
        let detail = try #require(found.detail(now: Self.day))
        #expect(detail == "Counted · " + ReadTime.text(Self.day.addingTimeInterval(-3 * 86_400), now: Self.day))
        #expect(found.others.count == 1 && found.others[0].text.hasPrefix(Int64(1_284_000).formatted()))
    }

    /// More rows than that are known to be there.
    @Test func aPartDoesNotHideALargerEstimate() throws {
        let small = try rows([count(400_000, .atLeast)])
        #expect(small.value == Int64(1_284_000).formatted() && small.mark == .estimated)
        #expect(small.others.first?.text.hasPrefix("At least \(Int64(400_000).formatted())") == true)
        let large = try rows([count(2_000_000, .atLeast)])
        #expect(large.value == "At least \(Int64(2_000_000).formatted())")
        #expect(try rows([count(400_000, .atLeast)], estimate: nil).value == "At least \(Int64(400_000).formatted())")
    }

    /// After TRUNCATE the server knows that there is no row.
    @Test func aNewerCertainNumberTakesThePlaceOfAnOldCount() throws {
        let empty = Evidence(count: .exact, source: .emptyStorage)
        var stats = ObjectReading<TableStats>()
        stats.finish(TableStats(estimatedRowCount: 0, sizeBytes: 0, engine: nil, comment: nil, rowEvidence: empty), at: Self.day)
        func rows(_ counted: Measurements.Kept) throws -> ObjectFact {
            try #require(ObjectText.facts(of: ObjectSamples.object(), on: .postgres, stats, isRead: true, counted: [counted], now: Self.day).first)
        }
        let found = try rows(count(1_290_412, daysAgo: 21))
        #expect(found.value == "0" && found.readAt == Self.day)
        #expect(found.others.isEmpty)
        // One that was counted after it.
        #expect(try rows(count(3)).value == "3")
    }

    /// A table has at least the rows that were passed.
    @Test func aLaterPartThatIsLargerDisprovesAnOldCount() throws {
        let least = "At least \(Int64(800_000).formatted())"
        // As a page of a SQLite file counts for a second.
        let opened = try #require(ObjectText.facts(
            of: ObjectSamples.object(schema: nil), on: .sqlite, ObjectReading(), isRead: true, uncounted: .tookTooLong,
            passed: .init(count: 800_000, isComplete: false, readAt: Self.day), counted: [count(100, daysAgo: 365)], now: Self.day
        ).first)
        #expect(opened.value == least && opened.mark == .measured)
        #expect(opened.others.count == 1 && opened.others[0].text.hasPrefix("100"))
        let stored = try rows([count(100, daysAgo: 365), count(800_000, .atLeast, daysAgo: 1)])
        #expect(stored.value == least)
        // The whole count, and then the estimate.
        #expect(stored.others.count == 2 && stored.others[0].text.hasPrefix("100"))
        let smaller = try rows([count(1_000_000, daysAgo: 2), count(800_000, .atLeast, daysAgo: 1)])
        #expect(smaller.value == Int64(1_000_000).formatted())
    }

    @Test func aTableThatHasChangedIsSaid() throws {
        let mark = Measurements.mark(of: Self.columns)
        #expect(try rows([count(5, mark: mark)]).note == "Counted")
        #expect(try rows([count(5, mark: "another")]).note == "Counted · The columns of the table have changed since")
    }

    @Test func aNumberThatIsNotKeptSaysSo() async throws {
        #expect(try rows([count(5, isStored: false)]).note == "Counted · Not kept")
        for (hasColumns, isSaved, isStoreWritable) in [(true, true, true), (false, true, true), (true, false, true), (true, true, false)] {
            let stand = ReadingStand()
            if !hasColumns { stand.columns = nil }
            (stand.isSaved, stand.isStoreWritable) = (isSaved, isStoreWritable)
            let state = await page(stand), model = try await counting(state)
            stand.give(ReadingStand.result(rows: 5, .finished))
            await model.settle()
            let shown = try #require(state.counted.first)
            #expect(shown.isStored == (hasColumns && isSaved && isStoreWritable))
            #expect((shown.tableMark == nil) == !hasColumns)
        }
    }

    /// The clock was wrong when it was counted.
    @Test func aTimeThatLiesAheadIsNotShown() throws {
        let found = try rows([count(5, daysAgo: -4)])
        #expect(found.readAt == nil && found.evidence?.readAt == nil)
        #expect(found.note == "Counted · It is not known when")
    }

    // MARK: On the page

    private func page(_ stand: ReadingStand, driver: DriverID = .postgres, _ server: ObjectServer = ObjectServer()) async -> ObjectTabState {
        let state = ObjectTabState(
            ObjectSamples.object(), at: .overview, driver: driver, database: "shop", reader: server.reader,
            newRowCount: { stand.model(of: $0.object.ref) }, pasteboard: .withUniqueName(), now: { ObjectSamples.day }
        )
        state.show(.overview)
        await state.waitUntilRead()
        return state
    }

    /// Begins a count of the rows of a page.
    private func counting(_ state: ObjectTabState) async throws -> ReadingModel {
        state.countRows()
        let model = try #require(state.rowCount)
        model.load()
        await model.settle()
        model.start()
        return model
    }

    @Test func theStoredCountsComeWithThePage() async {
        let server = ObjectServer(), stored = count(7, daysAgo: 2)
        server.change { $0.counted = [stored] }
        let state = await page(ReadingStand(), server)
        #expect(state.counted == [stored])
        // The store could not be read, so what is there stays.
        server.change { $0.counted = nil }
        state.read()
        await state.waitUntilRead()
        #expect(state.counted == [stored])
    }

    @Test func aCountIsOnThePageAtOnce() async throws {
        let stand = ReadingStand(), state = await page(stand), model = try await counting(state)
        stand.give(ReadingStand.result(rows: 1_290_412, .finished))
        await model.settle()
        #expect(state.counted.map(\.number.value) == [1_290_412])
        #expect(state.counted.first?.tableMark == Measurements.mark(of: Self.columns))
        state.closeRowCount()
        #expect(state.rowCount == nil && state.counted.count == 1)
    }

    /// The page can be older than the count, which would then say of itself
    /// that the table has changed since.
    @Test func newColumnsReadThePageAgain() async throws {
        let stand = ReadingStand(), server = ObjectServer(), state = await page(stand, server)
        for (columns, isNew) in [(ObjectSamples.orders.columns, false), (Self.columns, true)] {
            stand.columns = columns
            let model = try await counting(state), before = state.revision
            stand.give(ReadingStand.result(rows: 5, .finished))
            await model.settle()
            #expect((state.revision > before) == isNew)
            state.closeRowCount()
        }
        let asked = server.asked.count { $0 == .detail }
        state.readIfNeeded()
        await state.waitUntilRead()
        #expect(server.asked.count { $0 == .detail } == asked + 1)
    }

    /// The values of rows are data of persons.
    @Test func theAssistantIsToldNumbersAlone() async throws {
        let stand = ReadingStand(), state = await page(stand), model = try await counting(state)
        let everything = TabReader(names: ["orders"], language: .sql(.postgres), access: TabAccess(givesRows: true, keepsOwnText: true))
        #expect(TabFacts(state, everything).part(limit: 200_000).text.contains("The rows are being counted now"))
        let values = RowValues(counts: [(value: .text("ann@example.com"), rows: 3)], isComplete: true)
        stand.give(ReadingStand.result(rows: 1_290_412, .finished, values: ["email": values]))
        await model.settle()
        let said = TabFacts(state, everything).part(limit: 200_000).text
        #expect(said.contains("The user had the rows counted: 1290412, at "), "\(said)")
        #expect(!said.contains("ann@example.com") && !said.contains("being counted now"), "\(said)")
    }

    @Test func closingTheTabAsks() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, stand = ReadingStand()
            stand.whenPaused = ReadingStand.result(rows: 5, .early(.stopped), canGoOn: true)
            stand.list = { item, untilOver in workspace.runningWork.start(item) { _ in await untilOver() } }
            let state = await page(stand)
            workspace.openTab(.object(state))
            let id = WorkspaceTab.object(state).id
            #expect(workspace.unsavedWork(before: .closingTabs).items.isEmpty)
            let model = try await counting(state)
            let reading = [UnsavedWork.Item.runningReading(of: "orders", keepsNumbers: true)]
            stand.give(ReadingStand.result(rows: 3))
            try await until { await model.result != nil }
            #expect(workspace.unsavedWork(before: .closingTabs).items == reading)
            // Named once by a step that ends the connection.
            for step in [UnsavedWork.Step.closingWindow, .disconnecting] { #expect(workspace.unsavedWork(before: step).items == reading) }

            workspace.closeTab(id: id)
            await model.settle()
            #expect(stand.pauses == 1)
            #expect(workspace.unsavedWork(before: .closingTabs).items.isEmpty)
        }
    }

    // MARK: In a workspace

    @Test func aCountIsStoredAndComesBack() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let table = try #require(workspace.objects.first { $0.name == "t" })
            workspace.showObject(table, at: .overview)
            guard case .object(let state)? = workspace.activeTab else { throw DriverError.notConnected }
            await state.waitUntilRead()
            state.countRows()
            let model = try #require(state.rowCount)
            model.load()
            await model.settle()
            #expect(model.problem == nil)
            model.way = .whole
            model.start()
            await model.settle()
            #expect(model.result?.end == .finished)
            #expect(state.counted.map(\.number.value) == [0])
            let stored = try #require(await workspace.countedRows(of: table))
            #expect(stored.map(\.number.value) == [0])
            #expect(stored.first?.tableMark == state.counted.first?.tableMark)
        }
    }

    /// The rows have no number of their own, so that only a last look at the
    /// table lets the number stand. An open transaction is ended with the
    /// session.
    @Test(arguments: [false, true])
    func theRowsSoFarAreKeptWhenTheSessionEnds(isInTransaction: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, table = TableRef(name: "visits")
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session), store = try #require(workspace.measurements(in: nil))
            for sql in [
                "CREATE TABLE visits (note TEXT)",
                "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) INSERT INTO visits SELECT 'a' FROM n",
            ] {
                for try await _ in session.connection.execute(sql) {}
            }
            var around = BoundedReader.Surroundings()
            around.patience.forTheLastLook = .seconds(100)
            // Between two parts, until the reading is stopped.
            around.clock.rest = { _ in try await Task.sleep(for: .seconds(1_000)) }
            let reading = TableReading(table: table, measures: [.rows]), reader = BoundedReader(session: session, in: around)
            var work = workspace.readingWork(for: reading)
            work.run = { way, limits, mark in
                var limits = limits
                limits.rests = true
                return reader.run(reading, as: way, within: limits, from: mark)
            }
            work.columns = { Self.columns }
            let model = ReadingModel(reading, work: work)
            model.load()
            await model.settle()
            model.way = .parts
            model.start()
            try await until { await (model.result?.rowsRead ?? 0) > 0 }
            if isInTransaction {
                let hasBegun = await workspace.transaction.begin(session: session)
                #expect(hasBegun)
                workspace.closeWorkspace()
            } else {
                workspace.disconnect()
            }
            await model.settle()

            #expect(model.result?.end == .early(.stopped) && model.isKept == true)
            let kept = try store.numbers(of: table)
            #expect(kept.map(\.value) == [10_000])
            #expect(kept.first?.evidence.count == .atLeast)
        }
    }

    /// A person started the count, also in production. Of the rows nothing
    /// but numbers may reach the disk.
    @Test(arguments: [false, true])
    func onlyNumbersAreStored(isProduction: Bool) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            var profile = try await fixture.profile("shop")
            if isProduction {
                profile.environment = .production
                workspace.save(profile: profile, secrets: ConnectionSecrets())
            }
            try await fixture.connect(profile)
            let table = try #require(workspace.objects.first { $0.name == "t" })
            let work = workspace.readingWork(for: TableReading(table: table.ref, measures: [.rows]))
            #expect(work.isProduction() == isProduction)
            let values = RowValues(counts: [(value: .text("ann@example.com"), rows: 3)], isComplete: true)
            let keep = try #require(work.keep)
            let isKept = await keep(ReadingStand.result(rows: 12, .finished, values: ["email": values]), Self.columns)
            #expect(isKept)
            let stored = try #require(await workspace.countedRows(of: table))
            #expect(stored.map(\.number.value) == [12])
            let files = try FileManager.default.contentsOfDirectory(at: fixture.folder, includingPropertiesForKeys: nil)
            #expect(files.contains { $0.lastPathComponent == "store.sqlite" })
            for file in files where file.lastPathComponent.hasPrefix("store.sqlite") {
                let holdsValue = try Data(contentsOf: file).range(of: Data("ann@example.com".utf8)) != nil
                #expect(!holdsValue, "\(file.lastPathComponent)")
            }
        }
    }

    @Test func theStatementOfACountIsNotRun() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let work = workspace.readingWork(for: TableReading(table: TableRef(name: "t"), measures: [.rows]))
            #expect(!work.isPrivate)
            let open = try #require(work.openStatement)
            open()
            let name = try #require(workspace.session).dialect.quoteIdentifier("t")
            #expect(fixture.openTexts == ["SELECT count(*) FROM \(name);"])
            guard case .editor(let document)? = workspace.activeTab else { throw DriverError.notConnected }
            #expect(!document.isRunning)
        }
    }
}
