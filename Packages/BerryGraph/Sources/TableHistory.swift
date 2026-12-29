import BerryStore
import Foundation

/// What the counters of one server say about the scans of an index. A replica
/// counts its own.
public struct IndexUse: Sendable, Equatable {
    /// What may be said about how long there was no scan.
    public enum Period: Sendable, Equatable {
        /// By the server, on whose counters the index can be newer.
        /// `wasReset` is false when they began for another reason than a
        /// reset. `watchedSince` is nil when it is no later day.
        case counted(since: Date, wasReset: Bool, watchedSince: Date?)
        /// The server does not say. There was no scan in any reading.
        case watched(since: Date)
        case unknown
    }

    /// How long an index is watched before it is called unused.
    public static let daysToWatch = 30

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

    public init(
        scans: Int64, isCounted: Bool = true, countsSince: Date? = nil, wasReset: Bool = false, watchedSince: Date? = nil,
        watchedUntil: Date? = nil, isOnStandby: Bool = false
    ) {
        self.scans = scans
        self.isCounted = isCounted
        self.countsSince = countsSince
        self.wasReset = wasReset
        self.watchedSince = watchedSince
        self.watchedUntil = watchedUntil
        self.isOnStandby = isOnStandby
    }

    /// The counters are of the last reading, which another connection than the
    /// one of `watch` can have made. So the watch counts only for the same
    /// index, counting period and number.
    init(_ counters: SchemaIndexCounters, watch: SchemaIndexWatch? = nil) {
        let since = counters.countsSince.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        let isCounted = counters.isCounted != false
        let isWatched = watch.map { $0.oid != nil && $0.oid == counters.oid && $0.scans == counters.idxScan
            && (since == nil || $0.countsSince == since) } ?? false
        let own = isCounted && isWatched ? watch : nil
        self.init(
            scans: counters.idxScan, isCounted: isCounted, countsSince: since, wasReset: counters.wasReset == true,
            watchedSince: own?.watchedSince, watchedUntil: own?.lastReadAt, isOnStandby: counters.isOnStandby == true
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

    /// Whether there was no scan for `daysToWatch` days of one counting
    /// period. The counters of a server that crashed yesterday are 0 for every
    /// index, and those of an index of yesterday too. Never on a standby: the
    /// primary has the same index and counts its own scans.
    public var isUnused: Bool {
        hasNoScans && !isOnStandby && countsSince != nil && timeWatched >= TimeInterval(Self.daysToWatch) * 86_400
    }

    public var period: Period {
        guard let countsSince else { return watchedSince.map(Period.watched) ?? .unknown }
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
        fields["counts_since"] = seconds(countsSince)
        fields["watched_since"] = seconds(watchedSince)
        fields["watched_until"] = seconds(watchedUntil)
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
            watchedUntil: date("watched_until"), isOnStandby: attributes["standby"] == "true"
        )
    }
}

/// The recorded numbers of one table on the server that a connection was
/// opened to.
public struct TableHistory: Sendable, Equatable {
    /// The first reading first.
    public let days: [SchemaStatsDay]
    /// By name, as the last reading found them. Empty when that was of another
    /// server.
    public let indexes: [String: IndexUse]
    /// Whether the connection has readings of the table from when it led to
    /// another server or database.
    public let hasDaysOfAnotherPlace: Bool

    public init(days: [SchemaStatsDay], indexes: [String: IndexUse] = [:], hasDaysOfAnotherPlace: Bool = false) {
        self.days = days
        self.indexes = indexes
        self.hasDaysOfAnotherPlace = hasDaysOfAnotherPlace
    }
}

extension GraphReader {
    /// What was recorded of one table. `place` is where the connection led
    /// when it was opened (`ConnectionProfile.placeFingerprint(database:)`).
    public func history(profileID: UUID, place: String, database: String?, name: String) throws -> TableHistory {
        let days = try store.schemaStatsDays(profileID: profileID, place: place, database: database, name: name)
        var indexes: [String: IndexUse] = [:]
        // The counters are kept once for a connection, so they can be from
        // another server than `place`, which has no day with these numbers.
        if let last = try store.schemaStats(profileID: profileID, database: database, name: name), days.contains(where: { $0.has(last) }) {
            indexes = IndexUse.uses(
                Self.indexCounters(of: last),
                try store.schemaIndexWatches(profileID: profileID, place: place, objects: [(database, name)])
            )
        }
        return TableHistory(
            days: days, indexes: indexes,
            hasDaysOfAnotherPlace: try store.hasStatsOfAnotherPlace(
                profileID: profileID, than: place, database: database, name: name
            )
        )
    }
}

extension SchemaStatsDay {
    fileprivate func has(_ stats: SchemaStatsRecord) -> Bool {
        rows == stats.rows && sizeBytes == stats.sizeBytes && seqScan == stats.seqScan && idxScan == stats.idxScan
            && countsSince == stats.countsSince
    }
}
