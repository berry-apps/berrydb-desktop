import BerryDriverKit
import Foundation

/// The answers to the statements that read the same rows.
struct ReadingPiece: Sendable, Equatable {
    private(set) var rows: Int64 = 0
    /// Without a longest text where no row had a value.
    private(set) var numbers: [ReadingMeasure: Int64] = [:]
    /// By `ReadingMeasure.values`. A list that could not be read is missing.
    private(set) var lists: [ReadingMeasure: [BerryValue: Int64]] = [:]
    /// What follows the numbers where the answer ends with the key.
    private(set) var key: [BerryValue] = []

    /// Takes the answer to `ReadingStatement.Answer.totals(measures, …)`.
    mutating func take(_ answer: [[BerryValue]], for measures: [ReadingMeasure]) throws {
        guard let row = answer.first, row.count > measures.count, let rows = Self.number(row[0]) else { throw DriverError.unreadableAnswer }
        self.rows = rows
        for (measure, value) in zip(measures, row.dropFirst()) where !value.isNull {
            guard let number = Self.number(value) else { throw DriverError.unreadableAnswer }
            numbers[measure] = number
        }
        key = Array(row.dropFirst(1 + measures.count))
    }

    /// Takes the answer to `ReadingStatement.Answer.values`.
    mutating func take(_ answer: [[BerryValue]], listedFor measure: ReadingMeasure) throws {
        var counts: [BerryValue: Int64] = [:]
        for row in answer {
            guard row.count == 2, let rows = Self.number(row[1]) else { throw DriverError.unreadableAnswer }
            counts[row[0], default: 0] += rows
        }
        lists[measure] = counts
    }

    static func number(_ value: BerryValue) -> Int64? {
        if case .int(let number) = value { return number }
        return value.displayString.flatMap { Int64($0) }
    }
}

/// What the pieces of a table that were read add up to.
struct ReadingTally: Sendable, Equatable {
    private enum List: Sendable, Equatable {
        /// Every value of the rows that were read.
        case all([BerryValue: Int64])
        /// The rows have more different values than these.
        case some([BerryValue: Int64])
        /// The list does not cover all rows that were read.
        case missing
    }

    /// How the rows that were read were chosen.
    enum Coverage: Sendable, Equatable {
        case wholeTable
        /// The table from its beginning up to some row.
        case beginning
        case sample(Evidence.SampleKind)
    }

    private(set) var rows: Int64 = 0
    private(set) var pieces = 0
    private var numbers: [ReadingMeasure: Int64] = [:]
    private var lists: [ReadingMeasure: List] = [:]

    init(for measures: [ReadingMeasure]) {
        for measure in measures {
            if case .values = measure { lists[measure] = .all([:]) }
        }
    }

    /// Whether another piece of the list `measure` can add something.
    func wants(_ measure: ReadingMeasure) -> Bool {
        if case .all? = lists[measure] { true } else { false }
    }

    mutating func add(_ piece: ReadingPiece) {
        let isFirst = pieces == 0
        pieces += 1
        rows += piece.rows
        for (measure, number) in piece.numbers {
            if case .longest = measure {
                numbers[measure] = max(numbers[measure] ?? number, number)
            } else {
                numbers[measure, default: 0] += number
            }
        }
        for (measure, list) in lists {
            guard case .values(_, let most) = measure else { continue }
            lists[measure] = Self.list(list, with: piece.lists[measure], atMost: most, isFirst: isFirst)
        }
    }

    private static func list(
        _ list: List, with found: [BerryValue: Int64]?, atMost most: Int, isFirst: Bool
    ) -> List {
        switch list {
        case .missing: return .missing
        // It is not asked for again, so its numbers would be too low.
        case .some: return .some([:])
        case .all(let counts):
            guard let found else { return .missing }
            let all = counts.merging(found, uniquingKeysWith: +)
            if found.count <= most, all.count <= most { return .all(all) }
            // Of the first piece each value has all its rows. Of a later one
            // the server gave some values and left out others.
            guard isFirst else { return .some([:]) }
            return .some(Dictionary(uniqueKeysWithValues: all.prefix(most).map { ($0.key, $0.value) }))
        }
    }

    /// The lists by column. They print nothing (`RowValues`).
    var values: [String: RowValues] {
        guard pieces > 0 else { return [:] }
        var values: [String: RowValues] = [:]
        // The longest list of a column stands last.
        for (measure, list) in lists.sorted(by: { Self.most($0.key) < Self.most($1.key) }) {
            guard case .values(let column, _) = measure else { continue }
            switch list {
            case .all(let counts): values[column] = RowValues(counts: Self.sorted(counts), isComplete: true)
            case .some(let counts): values[column] = RowValues(counts: Self.sorted(counts), isComplete: false)
            case .missing: break
            }
        }
        return values
    }

    private static func most(_ measure: ReadingMeasure) -> Int {
        if case .values(_, let most) = measure { most } else { 0 }
    }

    /// The most frequent first.
    private static func sorted(_ counts: [BerryValue: Int64]) -> [(value: BerryValue, rows: Int64)] {
        counts.map { (value: $0.key, rows: $0.value) }.sorted {
            $0.rows != $1.rows ? $0.rows > $1.rows : ($0.value.fullText ?? "") < ($1.value.fullText ?? "")
        }
    }

    /// The numbers of `measures`, each with how it is known.
    func numbers(
        of measures: [ReadingMeasure], from coverage: Coverage, reason: Evidence.Reason?, began: Date?, ended: Date?
    ) -> [ReadingResult.Number] {
        // One statement has no time from which it read.
        let began = pieces > 1 ? began : nil
        return measures.compactMap { measure -> ReadingResult.Number? in
            if case .values = measure { return nil }
            // That no row was read is a number only of an empty table.
            guard pieces > 0, rows > 0 || coverage == .wholeTable else {
                return ReadingResult.Number(
                    measure: measure, value: nil, evidence: Evidence(count: .notCounted, readAt: ended, reason: reason)
                )
            }
            let value = measure == .rows ? rows : numbers[measure]
            var count = Evidence.Count.sample
            var kind: Evidence.SampleKind?
            var why = reason
            switch coverage {
            case .wholeTable:
                count = .exact
                why = nil
            // "At least 0" would say nothing about the rows that were read.
            case .beginning where value == 0: kind = .first
            case .beginning: count = .atLeast
            case .sample(let chosen): kind = chosen
            }
            if value == nil {
                // No row had a text to measure.
                count = .notCounted
                kind = nil
                why = reason ?? .notGiven
            }
            return ReadingResult.Number(measure: measure, value: value, evidence: Evidence(
                count: count, source: .query, readAt: ended, readFrom: began, rowsRead: rows, sampleKind: kind, reason: why
            ))
        }
    }
}
