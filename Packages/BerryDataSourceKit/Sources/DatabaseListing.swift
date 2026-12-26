import BerryDriverKit

/// A connection to a server that holds several databases, of which the
/// connection works in one, as MongoDB's does.
public protocol DatabaseListing: DataSourceConnection {
    nonisolated var workingDatabase: String { get }

    /// The databases this account may see. The working database is missing as
    /// long as nothing was written to it.
    func databases() async throws -> [DatabaseInfo]
}
