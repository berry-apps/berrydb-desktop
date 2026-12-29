import BerryDriverKit
import Foundation

@testable import BerryCore
@testable import BerryUI

/// Stands in for the server and the person of a reading, and records what each
/// was asked.
@MainActor
final class ReadingStand {
    static let day = ObjectSamples.day

    var driver = DriverID.postgres
    var isProduction = false
    var isTransactionOpen = false
    var cost: Result<ReadingCost, any Error> = .success(ReadingStand.cost())
    /// What the person says to the question.
    var agrees = true
    var columns: [ColumnInfo]? = [ObjectSamples.column("id", "bigint", isKey: true)]
    /// The columns are not there before it has ended.
    var columnsWait: Task<Void, Never>?
    /// No other connection will ever see the database.
    var isPrivate = false
    /// Without it there is no place to keep the numbers.
    var isSaved = true
    /// Whether the store takes them.
    var isStoreWritable = true
    /// The last result of a reading that is told to end.
    var whenPaused: ReadingResult?
    /// Where the reading is listed while it goes on.
    var list: (@MainActor (UnsavedWork.Item, @escaping @MainActor () async -> Void) -> RunningWorkList.Work)?

    private(set) var questions: [ReadingQuestion] = []
    private(set) var runs: [(way: ReadingWay, limits: ReadingLimits, mark: ReadingMark?)] = []
    private(set) var said: [String] = []
    private(set) var kept: [ReadingResult] = []
    private(set) var pauses = 0
    private(set) var isConnectionClosed = false
    private(set) var openedStatements = 0
    private var results: AsyncStream<ReadingResult>.Continuation?

    func model(of table: TableRef = TableRef(database: "public", name: "orders"), _ measures: [ReadingMeasure] = [.rows]) -> ReadingModel {
        var work = ReadingModel.Work(
            driver: driver, cost: { try self.cost.get() },
            run: { way, limits, mark in
                self.runs.append((way, limits, mark))
                let (results, continuation) = AsyncStream.makeStream(of: ReadingResult.self)
                self.results = continuation
                return results
            }
        )
        work.place = "Shop — db.example.com · shop"
        work.isProduction = { self.isProduction }
        work.isTransactionOpen = { self.isTransactionOpen }
        work.pause = { await self.pause() }
        work.closeConnection = { await self.closeConnection() }
        work.columns = {
            await self.columnsWait?.value
            return self.columns
        }
        if isSaved {
            work.keep = { result, _ in
                guard self.isStoreWritable else { return false }
                self.kept.append(result)
                return true
            }
        }
        work.ask = { question in
            self.questions.append(question)
            return self.agrees
        }
        work.list = { item, untilOver in self.list?(item, untilOver) }
        work.say = { self.said.append($0) }
        work.isPrivate = isPrivate
        work.openStatement = { self.openedStatements += 1 }
        return ReadingModel(TableReading(table: table, measures: measures), work: work)
    }

    /// A result of the reading that goes on. The last one has an end.
    func give(_ result: ReadingResult) {
        results?.yield(result)
        if result.end != nil { results?.finish() }
    }

    private func pause() {
        pauses += 1
        if let whenPaused { give(whenPaused) }
    }

    private func closeConnection() { isConnectionClosed = true }

    // MARK: Samples

    static func cost(
        rows: Int64? = 1_284_000, bytes: Int64? = 268_435_456, offers: [ReadingCost.Offer]? = nil,
        notOffered: [ReadingWay: ReadingCost.Note] = [:], usual: ReadingWay? = .parts, asksFirst: Bool = false,
        otherTables: [TableRef] = []
    ) -> ReadingCost {
        let evidence = rows == nil
            ? Evidence(count: .notCounted, reason: .noStatistics)
            : Evidence(count: .estimate, source: .statistics(.refreshed(day.addingTimeInterval(-3 * 86_400))), readAt: day, refreshCommand: "ANALYZE")
        let all = [
            ReadingCost.Offer(way: .sample(rows: 50_000), rows: 50_000), ReadingCost.Offer(way: .parts, rows: rows, parts: 129),
            ReadingCost.Offer(way: .whole, rows: rows),
        ]
        return ReadingCost(
            tableRows: rows, tableBytes: bytes, rowEvidence: evidence, otherTables: otherTables, offers: offers ?? all, notOffered: notOffered,
            usual: usual, asksFirst: asksFirst
        )
    }

    /// Of a table that has no key, or whose plan reads all of it.
    static func onlyWhole(_ note: ReadingCost.Note = .noKey) -> ReadingCost {
        cost(offers: [ReadingCost.Offer(way: .whole, rows: 1_284_000)], notOffered: [.parts: note], usual: nil)
    }

    static let mark = ReadingMark(place: .key([]))

    /// Of a relationship: each row has a value in its columns, and
    /// `withoutParent` of them have no match.
    static func check(_ reading: TableReading, rows: Int64, withoutParent: Int64, _ end: ReadingResult.End? = nil) -> ReadingResult {
        let evidence = Evidence(count: end == .finished ? .exact : .atLeast, source: .query, readAt: day, rowsRead: rows)
        let numbers = reading.measures.compactMap { measure -> ReadingResult.Number? in
            let value: Int64
            switch measure {
            case .rows, .filled: value = rows
            case .withoutParent: value = withoutParent
            case .longest: value = 8
            case .values: return nil
            }
            return ReadingResult.Number(measure: measure, value: value, evidence: evidence)
        }
        return ReadingResult(numbers: numbers, rowsRead: rows, isOver: end != nil, end: end)
    }

    static func result(
        rows: Int64, _ end: ReadingResult.End? = nil, canGoOn: Bool = false, timeLeft: Duration? = nil, isWaiting: Bool = false,
        values: [String: RowValues] = [:], notes: [ReadingCost.Note] = [], at date: Date = day
    ) -> ReadingResult {
        let reason: Evidence.Reason? = if case .early(let reason)? = end { reason } else { nil }
        // Without a row there is no number, unless the table has none.
        let isKnown = rows > 0 || end == .finished
        let count: Evidence.Count = end == .finished ? .exact : isKnown ? .atLeast : .notCounted
        let number = ReadingResult.Number(
            measure: .rows, value: isKnown ? rows : nil, evidence: Evidence(count: count, source: .query, readAt: date, rowsRead: rows, reason: reason)
        )
        return ReadingResult(
            numbers: [number], values: values, rowsRead: rows, timeLeft: timeLeft, isOver: end != nil, mark: canGoOn ? mark : nil, end: end,
            notes: notes, isWaiting: isWaiting
        )
    }
}
