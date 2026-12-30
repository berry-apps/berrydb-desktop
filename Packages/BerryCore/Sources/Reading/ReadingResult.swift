import BerryDriverKit

/// What a reading has found so far. A number that was not read is nil and
/// never 0.
public struct ReadingResult: Sendable {
    public struct Number: Sendable, Equatable {
        public let measure: ReadingMeasure
        /// Nil when there is none, and `evidence` says why.
        public let value: Int64?
        public let evidence: Evidence

        public init(measure: ReadingMeasure, value: Int64?, evidence: Evidence) {
            self.measure = measure
            self.value = value
            self.evidence = evidence
        }
    }

    /// Why a reading has ended.
    public enum End: Sendable, Equatable {
        /// All rows that were asked for were read. A list of values that the
        /// server did not give is absent from `values`.
        case finished
        /// As many rows were read as `ReadingLimits.mostRows` allows.
        case rowLimit
        /// The columns or the key are not those that the reading began with,
        /// or its rows have moved, so the parts do not belong together. There
        /// are no numbers, and only a new reading gives some.
        case tableChanged
        /// The table cannot be read on in parts: by the plan each of them
        /// would read a whole table, or a row has a key that the next part
        /// cannot begin at. What was read until then stays. The offers of the
        /// cost are the ways that are left.
        case notInParts(ReadingCost)
        /// The reading was ended before that. The reason has no words of a
        /// server, which can quote a value.
        case early(Evidence.Reason)
    }

    /// One for each measure but `ReadingMeasure.values`. After an early end of
    /// a reading in parts they are "at least", or those of a sample of the
    /// first rows when nobody could tell whether rows have moved meanwhile.
    public let numbers: [Number]
    /// Of the columns that `ReadingMeasure.values` was asked for. One whose list
    /// does not cover all rows of `rowsRead` is not in it, as when the statement
    /// for the list failed, or the list of one part is missing.
    public let values: [String: RowValues]
    public let rowsRead: Int64
    /// Of the table, by the estimate of the server. 1 only when all of it was
    /// read. Nil when it is not known.
    public let share: Double?
    /// At the pace so far. Nil before the first part is over.
    public let timeLeft: Duration?
    public let isOver: Bool
    /// To go on from here. Nil when the table was read to its end, and when
    /// there is nothing to go on from: before the first part, after a sample
    /// or a reading in one go, and when the table cannot be read on in parts.
    public let mark: ReadingMark?
    /// Nil while the reading goes on.
    public let end: End?
    /// What was found out about the way after the reading began.
    public let notes: [ReadingCost.Note]
    /// Whether the reading waits for another one on the same server.
    public internal(set) var isWaiting: Bool

    public init(
        numbers: [Number], values: [String: RowValues] = [:], rowsRead: Int64, share: Double? = nil, timeLeft: Duration? = nil,
        isOver: Bool, mark: ReadingMark? = nil, end: End? = nil, notes: [ReadingCost.Note] = [], isWaiting: Bool = false
    ) {
        self.numbers = numbers
        self.values = values
        self.rowsRead = rowsRead
        self.share = share
        self.timeLeft = timeLeft
        self.isOver = isOver
        self.mark = mark
        self.end = end
        self.notes = notes
        self.isWaiting = isWaiting
    }

    /// Nil when the reading did not ask for it.
    public func number(_ measure: ReadingMeasure) -> Number? { numbers.first { $0.measure == measure } }
}

/// The values of a column, each with its number of rows, in all the rows that
/// were read (`ReadingResult.rowsRead`) and never in a part of them. They are
/// data of persons: held in memory, neither stored nor printed.
public struct RowValues: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let counts: [(value: BerryValue, rows: Int64)]
    /// False when these rows have more different values than are listed, and for
    /// no other reason. A list that was not read to its end for another one is
    /// not given at all.
    public let isComplete: Bool

    public init(counts: [(value: BerryValue, rows: Int64)], isComplete: Bool) {
        self.counts = counts
        self.isComplete = isComplete
    }

    public var description: String { "RowValues" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
