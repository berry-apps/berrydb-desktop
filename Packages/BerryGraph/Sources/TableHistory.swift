import BerryDriverKit
import BerryStore
import Foundation

/// What the counters of one server say about the use of an index. A replica
/// counts its own.
public struct IndexUse: Sendable, Equatable {
    /// What may be said about how long there was no scan.
    public enum Period: Sendable, Equatable {
        /// By the server, on whose counters the index can be newer.
        /// `wasReset` is false when they began for another reason than a
        /// reset. `watchedSince` is nil when it is no later day.
        case counted(since: Date, wasReset: Bool, watchedSince: Date?)
        /// The server does not say, or can have cleared its counters since. There
        /// was no use in any reading.
        case watched(since: Date)
        case unknown
    }

    /// How long an index is watched before the lack of a use is worth a
    /// question.
    public static let daysToWatch = 30
    /// How long before it is called unused, and a statement to drop it is
    /// offered: a month of 31 days and some more, so that the work at the end of
    /// a month was seen also when it came late.
    public static let daysToCallUnused = 35

    /// Only PostgreSQL counts scans. SQL Server counts seeks and lookups as
    /// well, and MySQL and MariaDB the rows, so only 0 is alike.
    public let scans: Int64
    /// False while the server does not count: `scans` is then an old number.
    public let isCounted: Bool
    /// Since when the server has counted. A crash sets it anew, as a reset
    /// does, and a server that takes over has its own. Nil when it does not
    /// say.
    public let countsSince: Date?
    public let wasReset: Bool
    /// The first and the last reading of the present counting period. Nil when
    /// none was kept, or when it cannot be told that they were of this index.
    public let watchedSince: Date?
    public let watchedUntil: Date?
    public let isOnStandby: Bool
    /// The last use that the server recorded. Nil when it recorded none or
    /// does not keep the date.
    public let lastScan: Date?
    /// Whether the counters can have been cleared after `countsSince`, which is
    /// then only the start of the server. So it is on every engine but
    /// PostgreSQL.
    public let isStartLoose: Bool

    public init(
        scans: Int64, isCounted: Bool = true, countsSince: Date? = nil, wasReset: Bool = false, watchedSince: Date? = nil,
        watchedUntil: Date? = nil, isOnStandby: Bool = false, lastScan: Date? = nil, isStartLoose: Bool = false
    ) {
        self.scans = scans
        self.isCounted = isCounted
        self.countsSince = countsSince
        self.wasReset = wasReset
        self.watchedSince = watchedSince
        self.watchedUntil = watchedUntil
        self.isOnStandby = isOnStandby
        self.lastScan = lastScan
        self.isStartLoose = isStartLoose
    }

    /// The counters are of the last reading, which another connection than the
    /// one of `watch` can have made. So the watch counts only for the same
    /// index, counting period and number.
    init(_ counters: SchemaIndexCounters, watch: SchemaIndexWatch? = nil) {
        func date(_ seconds: Int64?) -> Date? { seconds.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
        let isCounted = counters.isCounted != false
        let isWatched = watch.map { $0.oid != nil && $0.oid == counters.oid && $0.scans == counters.idxScan
            && (counters.countsSince == nil || counters.isOfPeriod(from: Int64($0.countsSince.timeIntervalSince1970))) } ?? false
        let own = isCounted && isWatched ? watch : nil
        self.init(
            scans: counters.idxScan, isCounted: isCounted, countsSince: date(counters.countsSince), wasReset: counters.wasReset == true,
            watchedSince: own?.watchedSince, watchedUntil: own?.lastReadAt, isOnStandby: counters.isOnStandby == true,
            lastScan: date(counters.lastScan), isStartLoose: counters.isStartLoose == true
        )
    }

    /// Whether the server counts and has counted none.
    public var hasNoScans: Bool { isCounted && scans == 0 }

    /// Whether the lack of scans says something about the index: one that
    /// keeps values unique does so without a scan.
    public func hasNoScans(isUnique: Bool) -> Bool { hasNoScans && !isUnique }

    /// Between the first and the last reading, in seconds.
    var timeWatched: TimeInterval {
        guard let watchedSince, let watchedUntil else { return 0 }
        return watchedUntil.timeIntervalSince(watchedSince)
    }

    private static let timeToWatch = TimeInterval(daysToWatch) * 86_400

    /// Whether there was no scan for `daysToCallUnused` days of one counting
    /// period. The counters of a server that crashed yesterday are 0 for every
    /// index, and those of an index of yesterday too. Never on a standby: the
    /// primary has the same index and counts its own scans. Never either where
    /// the counters can have been cleared between two readings.
    public var isUnused: Bool {
        guard let unusedFrom, let watchedUntil else { return false }
        return watchedUntil >= unusedFrom
    }

    /// From when on `isUnused` can be so, if no use is counted until then. Nil
    /// where it cannot, whatever is read.
    var unusedFrom: Date? {
        guard hasNoScans, !isOnStandby, countsSince != nil, !isStartLoose, watchedUntil != nil else { return nil }
        return watchedSince?.addingTimeInterval(TimeInterval(Self.daysToCallUnused) * 86_400)
    }

    /// Whether no use is known of the `daysToWatch` days before `date`, by the
    /// server or in every reading. It says less than `isUnused`: only that this
    /// is worth a question. Never on a standby.
    public func isIdle(at date: Date) -> Bool {
        guard isCounted, !isOnStandby else { return false }
        if let lastScan { return date.timeIntervalSince(lastScan) >= Self.timeToWatch }
        return hasNoScans && timeWatched >= Self.timeToWatch
    }

    public var period: Period {
        guard let countsSince, !isStartLoose else { return watchedSince.map(Period.watched) ?? .unknown }
        let isSameDay = watchedSince.map { Calendar.current.isDate($0, inSameDayAs: countsSince) } ?? true
        return .counted(since: countsSince, wasReset: wasReset, watchedSince: isSameDay ? nil : watchedSince)
    }

    static func uses(_ counters: [String: SchemaIndexCounters], _ watches: [SchemaIndexWatch]) -> [String: IndexUse] {
        let byIndex = Dictionary(watches.map { ($0.index, $0) }, uniquingKeysWith: { first, _ in first })
        return Dictionary(uniqueKeysWithValues: counters.map { ($0.key, IndexUse($0.value, watch: byIndex[$0.key])) })
    }

    // MARK: Attributes of a node

    /// `unused` says only that there is no scan, and is left out while the
    /// server does not count. Times are in seconds since 1970.
    var attributes: [String: String] {
        func seconds(_ date: Date?) -> String? { date.map { String(Int64($0.timeIntervalSince1970)) } }
        var fields = ["idx_scan": String(scans)]
        if isCounted { fields["unused"] = String(hasNoScans) }
        if wasReset { fields["counts_reset"] = "true" }
        if isOnStandby { fields["standby"] = "true" }
        if isStartLoose { fields["loose_start"] = "true" }
        fields["counts_since"] = seconds(countsSince)
        fields["watched_since"] = seconds(watchedSince)
        fields["watched_until"] = seconds(watchedUntil)
        fields["last_scan"] = seconds(lastScan)
        return fields
    }

    /// Nil for a node without the number of scans.
    init?(attributes: [String: String]) {
        guard let scans = attributes["idx_scan"].flatMap({ Int64($0) }) else { return nil }
        func date(_ key: String) -> Date? {
            attributes[key].flatMap { Int64($0) }.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        }
        self.init(
            scans: scans, isCounted: attributes["unused"] != nil, countsSince: date("counts_since"),
            wasReset: attributes["counts_reset"] == "true", watchedSince: date("watched_since"),
            watchedUntil: date("watched_until"), isOnStandby: attributes["standby"] == "true", lastScan: date("last_scan"),
            isStartLoose: attributes["loose_start"] == "true"
        )
    }
}

/// The recorded numbers of one table on the server that a connection was
/// opened to.
public struct TableHistory: Sendable, Equatable {
    /// The first reading first.
    public let days: [SchemaStatsDay]
    /// By name, as the last reading found them. Empty when that was of another
    /// server or database.
    public let indexes: [String: IndexUse]
    /// Whether the connection has readings of the table from when it led to
    /// another server or database.
    public let hasDaysOfAnotherPlace: Bool
    /// Why the server does not count the use of `indexes`. Nil when it does,
    /// and when the reason was not stored.
    public let notCounted: Evidence.Reason?

    public init(
        days: [SchemaStatsDay], indexes: [String: IndexUse] = [:], hasDaysOfAnotherPlace: Bool = false, notCounted: Evidence.Reason? = nil
    ) {
        self.days = days
        self.indexes = indexes
        self.hasDaysOfAnotherPlace = hasDaysOfAnotherPlace
        self.notCounted = notCounted
    }
}

extension GraphReader {
    /// What was recorded of one table. `place` is where the connection led
    /// when it was opened (`ConnectionProfile.placeFingerprint(database:)`).
    public func history(profileID: UUID, place: String, database: String?, name: String) throws -> TableHistory {
        let days = try store.schemaStatsDays(profileID: profileID, place: place, database: database, name: name)
        var indexes: [String: IndexUse] = [:]
        var notCounted: Evidence.Reason?
        let reading = try store.lastStatistics(profileID: profileID, place: place, object: (database: database, name: name))
        if let last = reading.rows.first {
            indexes = IndexUse.uses(
                Self.indexCounters(of: last),
                try store.schemaIndexWatches(profileID: profileID, place: place, objects: [(database, name)])
            )
            notCounted = Self.reasonNotCounted(indexes, gaps: reading.gaps)
        }
        return TableHistory(
            days: days, indexes: indexes,
            hasDaysOfAnotherPlace: try store.hasStatsOfAnotherPlace(
                profileID: profileID, than: place, database: database, name: name
            ),
            notCounted: notCounted
        )
    }

    /// Why the server does not count `uses`, by what the last reading missed.
    /// Nil when it does. A row without `health` is of a version that left the
    /// text about an earlier reading in place.
    func reasonNotCounted(_ uses: [String: IndexUse], of stats: SchemaStatsRecord) throws -> Evidence.Reason? {
        guard stats.health != nil else { return nil }
        return Self.reasonNotCounted(uses, gaps: try store.statisticsGaps(profileID: stats.profileID))
    }

    /// - Parameter gaps: as the store has them, of the reading that gave `uses`.
    private static func reasonNotCounted(_ uses: [String: IndexUse], gaps: String?) -> Evidence.Reason? {
        guard uses.values.contains(where: { !$0.isCounted }) else { return nil }
        return FindingGap.read(gaps)?.first { $0.check == .indexIdle }?.reason
    }
}

extension SchemaStatsDay {
    /// Whether it holds the numbers of `stats`, which can be from another
    /// server than the day. A size of an earlier reading is not in the day of
    /// the last one.
    func has(_ stats: SchemaStatsRecord) -> Bool {
        guard seqScan == stats.seqScan, idxScan == stats.idxScan, countsSince == stats.countsSince else { return false }
        if rows == stats.rows, sizeBytes == stats.sizeBytes { return true }
        return rows == nil && sizeBytes == nil && stats.health?.sizeReadAt != nil
    }
}
