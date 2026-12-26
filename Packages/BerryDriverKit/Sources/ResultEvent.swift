import Foundation

/// Metadata for one column of a result set.
public struct ColumnMeta: Sendable, Hashable {
    public let name: String
    /// Type name declared by the DBMS (may be empty for computed expressions).
    public let declaredType: String

    public init(name: String, declaredType: String) {
        self.name = name
        self.declaredType = declaredType
    }
}

/// Statistics after a statement finishes running.
public struct QueryStats: Sendable {
    public let rowsAffected: Int64?
    public let duration: Duration
    /// Set when the read stopped before its end; see `PagedReading`.
    public let resume: PageCursor?
    /// Read capacity units the statement consumed, where the server bills
    /// reads that way and reported them.
    public let consumedCapacity: Double?
    /// The current database while the statement ran, on a connection that
    /// can change it (`DatabaseSwitching`). Nil when it has none, when it is
    /// not known, and when the statement itself changed it.
    public var database: String?
    /// Whether the values of a MySQL `TIMESTAMP` are moments, shown in UTC,
    /// and not times as the server sent them. With the statistics and not
    /// with the columns, since an empty result has none of these.
    public var showsTimestampsInUTC = false
    /// The time zones of the session in which the values of a MySQL
    /// `TIMESTAMP` were sent that are no moments: one, or more once pages are
    /// joined. An empty name stands for a zone that is not known. Empty when
    /// all are moments, and on a server that does not tell its zone.
    public var timestampZones: Set<String> = []
    public let notices: [ResultNotice]

    public init(
        rowsAffected: Int64?, duration: Duration, resume: PageCursor? = nil, consumedCapacity: Double? = nil,
        database: String? = nil, notices: [ResultNotice] = []
    ) {
        self.rowsAffected = rowsAffected
        self.duration = duration
        self.resume = resume
        self.consumedCapacity = consumedCapacity
        self.database = database
        self.notices = notices
    }
}

/// What the rows of a statement that succeeded do not say by themselves.
public enum ResultNotice: Sendable, Hashable {
    /// Some of the data did not answer, with the server's reason.
    case partial(reason: String?)
    /// The statement names no limit, the server set this one, and as many
    /// rows came.
    case limitOfServer(Int)
    /// As many rows came as the server gives at most, and the statement asks
    /// for more.
    case maximumOfServer(Int)
    /// Columns that are empty because the server cannot read their type.
    case unreadable(columns: [String])
    /// The server's own words.
    case warning(String)
}

/// Result stream event
/// Every kind of statement returns this stream (DDL/DML only emit `.complete`).
public enum ResultEvent: Sendable {
    case columns([ColumnMeta])
    /// Batches of 500–1000 rows (stream first, buffer later).
    case rows([[BerryValue]])
    case complete(QueryStats)
}
