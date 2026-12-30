import BerryDriverKit

/// Where a reading ends although the table has more rows. It is never started
/// again with higher limits by itself.
public struct ReadingLimits: Sendable, Equatable {
    /// For one statement.
    public var statement: Duration
    /// For all statements of the reading together, with the rests.
    public var run: Duration
    /// Nil for no limit.
    public var mostRows: Int64?
    /// Whether the reading waits after each part for as long as the part took,
    /// which leaves the server half of the time.
    public var rests: Bool

    public init(statement: Duration, run: Duration, mostRows: Int64? = nil, rests: Bool) {
        self.statement = statement
        self.run = run
        self.mostRows = mostRows
        self.rests = rests
    }

    /// The limits that hold until a person chooses others. A reading in
    /// production always rests.
    public static func usual(for way: ReadingWay, driver: DriverID, isProduction: Bool) -> ReadingLimits {
        // Where a SQLite file has no write-ahead log, whoever wants to commit
        // waits for the statement to end
        // (https://www.sqlite.org/lockingv3.html#writer_starvation).
        let short: Duration = driver == .sqlite ? .seconds(2) : .seconds(10)
        return switch way {
        case .sample(let rows):
            ReadingLimits(statement: short, run: .seconds(600), mostRows: Int64(rows), rests: isProduction)
        case .parts:
            ReadingLimits(statement: short, run: .seconds(600), mostRows: mostRowsInParts, rests: true)
        case .whole:
            ReadingLimits(statement: .seconds(60), run: .seconds(600), rests: isProduction)
        }
    }
}

/// Numbers of rows that decide how a table is read. They are chosen and not
/// measured: none comes from a run on a table of many million rows.
extension ReadingLimits {
    /// A table with fewer rows is read whole unless a person chooses another
    /// way.
    static let smallTable: Int64 = 100_000
    static let sampleRows = 50_000
    /// The size of the first part. The later ones follow the time that it took.
    static let firstPart = 10_000
    static let mostRowsInParts: Int64 = 10_000_000
    /// Of a PostgreSQL table whose number of rows is not known. It only sizes
    /// the first part.
    static let rowsPerPage: Double = 100
    /// However fast a server is, a part has no more rows.
    static let largestPart = 1_000_000
    /// Of texts and bytes in one answer.
    static let mostBytes = 1_048_576

    /// The time that the size of a part aims at.
    static func aim(for driver: DriverID) -> Duration { driver == .sqlite ? .milliseconds(500) : .seconds(2) }
}
