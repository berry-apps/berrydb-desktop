import Foundation

/// How a number is known: where it comes from, how old it is, and why there
/// is none.
public struct Evidence: Sendable, Hashable {
    /// What the number says about the real one.
    public enum Count: Sendable, Hashable {
        case exact, estimate
        /// A count that ended early. There can be more.
        case atLeast
        /// There is no number, and `reason` says why.
        case notCounted
    }

    public enum Source: Sendable, Hashable {
        /// What the server keeps about a table for its own use.
        case statistics(Age)
        /// A count that the table itself keeps.
        case tableCount
        /// Nothing is stored, so there can be no rows.
        case emptyStorage
        /// A query that read the rows.
        case query
        /// The space that the stored data takes. With an age it is from
        /// statistics, and without one the server measured it just now.
        case storedSize(Age?)
    }

    /// How old the statistics are.
    public enum Age: Sendable, Hashable {
        case refreshed(Date)
        case aboutSixHours
        /// The server does not say when it refreshed them.
        case notGiven
        /// The server calls the number approximate and has no time for it.
        case approximate
    }

    public enum Reason: Sendable, Hashable {
        /// The count would hold up the person's own statements.
        case onlyWhenAsked
        /// The server would read the whole table, which can cost money.
        case readsWholeTable
        case tookTooLong
        /// Somebody ended the count.
        case stopped
        case runsView
        case viewHoldsNoRows
        case noStatistics
        /// The server answered without a number.
        case notGiven
        /// With the words of the server.
        case failed(String)
    }

    public let count: Count
    public let source: Source?
    public var readAt: Date?
    public let rowsRead: Int64?
    public let reason: Reason?
    /// The server can answer with a number that it looked up a day ago.
    public let isKeptForADay: Bool
    /// The statement that refreshes the number, where there is one.
    public let refreshCommand: String?

    public init(
        count: Count, source: Source? = nil, readAt: Date? = nil, rowsRead: Int64? = nil, reason: Reason? = nil,
        isKeptForADay: Bool = false, refreshCommand: String? = nil
    ) {
        self.count = count
        self.source = source
        self.readAt = readAt
        self.rowsRead = rowsRead
        self.reason = reason
        self.isKeptForADay = isKeptForADay
        self.refreshCommand = refreshCommand
    }
}
