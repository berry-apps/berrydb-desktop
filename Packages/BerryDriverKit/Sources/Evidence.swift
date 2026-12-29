import Foundation

/// How a number or a finding is known: where it comes from, how old it is, and
/// why there is none.
///
/// It is stored as JSON beside its number, with the names of the cases and of
/// their values, so these do not change. An earlier version of the app reads
/// a case that it does not know as unknown, and does not notice a field or a
/// value that is new. So whatever makes a number less certain is a new case,
/// of `Count`, `Source` or `SampleKind`, and never a new field.
public struct Evidence: Codable, Sendable, Hashable {
    /// What the number says about the real one.
    public enum Count: Codable, Sendable, Hashable {
        case exact, estimate
        /// A count that ended early. There can be more.
        case atLeast
        /// It holds for the rows that were read, and `sampleKind` says how
        /// they were chosen.
        case sample
        /// There is no number, and `reason` says why.
        case notCounted
    }

    public enum Source: Codable, Sendable, Hashable {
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
        /// The text of a view, a routine or a trigger, which the app searched
        /// for names. The server did not say what they mean.
        case definitionText
        /// A later version of the app stored one that this version cannot
        /// read.
        case unknown
    }

    /// How old the statistics are.
    public enum Age: Codable, Sendable, Hashable {
        case refreshed(Date)
        case aboutSixHours
        /// The server does not say when it refreshed them.
        case notGiven
        /// The server calls the number approximate and has no time for it.
        case approximate
    }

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
        /// With the words of the server. Not for a reading of rows, whose
        /// errors can quote a value: that one keeps `serverError`.
        case failed(String)
        /// The right that the account lacks, in the words of the server.
        case missingRight(String)
        /// The setting that keeps the server from counting, with its value,
        /// such as `track_counts = off`.
        case serverDoesNotCount(String)
        /// The kind of database does not record it.
        case engineHasNone
        /// For a limit of its own or for somebody else, see
        /// `ServerErrorFields.isStop`.
        case stoppedByServer
        case connectionLost
        /// The two columns compare text by different rules.
        case cannotCompare
        /// Only the code: the words of an error can quote a value.
        case serverError(code: String?)
        /// It takes a statement for each table, and the reading had used the
        /// most that it runs. That number is the value.
        case overLimit(Int)
        /// Rows are read only when a person asks for it, and nobody did.
        case rowsNotChecked
        /// Somebody had some of the rows or columns read, and nothing was found
        /// in them. That says nothing about the others.
        case rowsCheckedInPart
        /// There is a number, from before the table changed.
        case tableChanged
        /// A later version of the app stored one that this version cannot
        /// read.
        case unknown
    }

    /// How the rows of a sample were chosen, since that says what it can miss.
    public enum SampleKind: String, Codable, Sendable {
        /// Whole pages of storage, chosen by the server.
        case pages
        /// The same, with rows that may not be committed yet, as SQL Server
        /// can read them for TABLESAMPLE
        /// (https://learn.microsoft.com/en-us/sql/t-sql/queries/from-transact-sql).
        case pagesUncommitted
        /// Some rows at each of many places, evenly spread between the
        /// smallest and the largest key.
        case spreadByKey
        /// In the order of the key.
        case firstAndLast
        /// Those that the reading came to first.
        case first
        /// A later version of the app stored one that this version cannot
        /// read.
        case unknown
    }

    public let count: Count
    public let source: Source?
    /// When it was read, or when a reading in parts ended.
    public var readAt: Date?
    /// When a reading in parts began. Nil for one statement.
    public var readFrom: Date?
    public let rowsRead: Int64?
    public var sampleKind: SampleKind?
    public let reason: Reason?
    /// The server can answer with a number that it looked up a day ago.
    public let isKeptForADay: Bool
    /// The statement that refreshes the number, where there is one.
    public let refreshCommand: String?

    public init(
        count: Count, source: Source? = nil, readAt: Date? = nil, readFrom: Date? = nil, rowsRead: Int64? = nil,
        sampleKind: SampleKind? = nil, reason: Reason? = nil, isKeptForADay: Bool = false, refreshCommand: String? = nil
    ) {
        self.count = count
        self.source = source
        self.readAt = readAt
        self.readFrom = readFrom
        self.rowsRead = rowsRead
        self.sampleKind = sampleKind
        self.reason = reason
        self.isKeptForADay = isKeptForADay
        self.refreshCommand = refreshCommand
    }

    /// A case that a later version of the app stored is read as unknown, so
    /// that the number and the rest of what is known about it stay.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func known<Value: Decodable>(_ key: CodingKeys, or unknown: Value?) -> Value? {
            do { return try values.decodeIfPresent(Value.self, forKey: key) } catch { return unknown }
        }
        // Without its worth the number counts as the least sure one, and
        // nothing is said about where it comes from.
        let worth = known(.count, or: Count?.none)
        if worth == nil, !values.contains(.count) {
            throw DecodingError.keyNotFound(CodingKeys.count, .init(codingPath: values.codingPath, debugDescription: "No count"))
        }
        count = worth ?? .estimate
        source = worth == nil ? .unknown : known(.source, or: .unknown)
        readAt = try values.decodeIfPresent(Date.self, forKey: .readAt)
        readFrom = try values.decodeIfPresent(Date.self, forKey: .readFrom)
        rowsRead = try values.decodeIfPresent(Int64.self, forKey: .rowsRead)
        sampleKind = known(.sampleKind, or: .unknown)
        reason = known(.reason, or: .unknown)
        isKeptForADay = try values.decodeIfPresent(Bool.self, forKey: .isKeptForADay) ?? false
        refreshCommand = try values.decodeIfPresent(String.self, forKey: .refreshCommand)
    }
}
