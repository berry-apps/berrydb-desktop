import Foundation

/// How a number or a finding is known: where it comes from, how old it is, and
/// why there is none.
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
        /// What the server stores about its tables, columns and keys.
        case catalog
        /// What the server counts while it works. `since` is nil when it does
        /// not say since when, or may have cleared the counters after that.
        case counters(since: Date?)
        /// The names and types of columns, without a look at their values.
        case names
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

    /// It is stored as JSON with what was not read, under the names of the
    /// cases, so these and their values do not change.
    public enum Reason: Codable, Sendable, Hashable {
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
        /// The right that the account lacks, in the words of the server.
        case missingRight(String)
        /// The setting that keeps the server from counting, with its value,
        /// such as `track_counts = off`.
        case serverDoesNotCount(String)
        /// The kind of database does not record it.
        case engineHasNone
        /// It takes a statement for each table, and the reading had used the
        /// most that it runs. That number is the value.
        case overLimit(Int)
        /// A later version of the app stored one that this version cannot
        /// read.
        case unknown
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
