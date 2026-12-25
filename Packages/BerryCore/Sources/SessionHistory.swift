import BerryDriverKit
import Foundation

/// The lists of the last minutes, kept in memory only.
///
/// Most sessions of a busy server sit idle and differ from one list to the
/// next in nothing but their ages. Lists share one record of such a session,
/// so that 5,000 of them cost a list 40 KB. The counts of each moment are kept
/// for the whole span; the lists themselves go, the oldest first, once they
/// take more than `byteLimit`.
public struct SessionHistory: Sendable {
    /// How many sessions did what.
    public struct Counts: Sendable, Equatable {
        public private(set) var active = 0
        public private(set) var waiting = 0
        public private(set) var idleInTransaction = 0

        public init(_ sessions: [SessionSnapshot] = []) {
            for session in sessions {
                switch session.state {
                case .waiting: waiting += 1
                case .active: active += 1
                case .idleInTransaction: idleInTransaction += 1
                case .idle, .background, .ending, .undoing, .unknown: break
                }
            }
        }

        public var highest: Int { max(active, waiting, idleInTransaction) }
    }

    public struct Moment: Sendable, Equatable, Identifiable {
        public let id: Int
        public let readAt: Date
        public let counts: Counts
        /// Nothing was read for a while before it.
        public let followsGap: Bool
    }

    /// A session as it was at `readAt`, and ever since but for its ages.
    private final class Record: Sendable {
        let session: SessionSnapshot
        let readAt: Date
        let bytes: Int

        init(_ session: SessionSnapshot, readAt: Date) {
            self.session = session
            self.readAt = readAt
            let texts = [
                session.key.id.text, session.key.start, session.user, session.database, session.clientAddress,
                session.application, session.rawState, session.query, session.wait, session.missingPrivilege,
                session.operation?.collection,
            ]
            let characters = texts.reduce(0) { $0 + ($1?.utf8.count ?? 0) }
            // The object's own header, and one for each text kept apart.
            bytes = MemoryLayout<SessionSnapshot>.stride + 200 + characters
        }
    }

    private struct List {
        let moment: Int
        let readAt: Date
        let records: [Record]
        let access: ActivityAccess
        let lockWaits: LockWaits?
        /// What the list takes apart from its records.
        let ownBytes: Int
        /// What its records take that the next list does not share.
        var unsharedBytes: Int
    }

    public static let span: TimeInterval = 15 * 60
    /// Enough for 15 minutes of an ordinary server, and little beside what
    /// the app itself takes.
    public static let byteLimit = 32 << 20
    /// The start of a statement tells which one it was. Whole ones, which can
    /// be megabytes, would push out the lists of all the other moments.
    public static let statementLimit = 2_000

    public private(set) var moments: [Moment] = []
    /// What the lists take, by count.
    public private(set) var bytes = 0
    /// Those of the newest moments, in their order.
    private var lists: [List] = []
    private var nextID = 0
    private let byteLimit: Int

    public init(byteLimit: Int = Self.byteLimit) {
        self.byteLimit = byteLimit
    }

    public mutating func add(_ listing: ServerActivityListing, followsGap: Bool = false) {
        // The clock was set back. What came before has no place on it.
        if let last = moments.last, listing.readAt < last.readAt {
            moments = []
            lists = []
            bytes = 0
        }
        moments.append(Moment(
            id: nextID, readAt: listing.readAt, counts: Counts(listing.sessions), followsGap: followsGap || moments.isEmpty
        ))
        let known = Dictionary((lists.last?.records ?? []).map { ($0.session.key, $0) }) { first, _ in first }
        var records: [Record] = []
        records.reserveCapacity(listing.sessions.count)
        var sharedBytes = 0
        var newBytes = 0
        for session in listing.sessions {
            let short = session.withStatement(cutTo: Self.statementLimit)
            if let record = known[short.key], Self.isSame(record, short, at: listing.readAt) {
                records.append(record)
                sharedBytes += record.bytes
            } else {
                let record = Record(short, readAt: listing.readAt)
                records.append(record)
                newBytes += record.bytes
            }
        }
        let waits = listing.lockWaits?.waits ?? []
        let ownBytes = records.count * MemoryLayout<Record>.stride
            + waits.reduce(0) { $0 + MemoryLayout<LockWait>.stride + ($1.object?.utf8.count ?? 0) }
        if let last = lists.indices.last { lists[last].unsharedBytes -= sharedBytes }
        lists.append(List(
            moment: nextID, readAt: listing.readAt, records: records, access: listing.access, lockWaits: listing.lockWaits,
            ownBytes: ownBytes, unsharedBytes: sharedBytes + newBytes
        ))
        bytes += ownBytes + newBytes
        nextID += 1
        dropOldest(before: listing.readAt.addingTimeInterval(-Self.span))
    }

    private static func isSame(_ record: Record, _ session: SessionSnapshot, at time: Date) -> Bool {
        record.session.hasOnlyAged(by: .seconds(time.timeIntervalSince(record.readAt)), until: session)
    }

    private mutating func dropOldest(before limit: Date) {
        moments.removeFirst(moments.prefix { $0.readAt < limit }.count)
        var dropped = 0
        while dropped < lists.count, bytes > byteLimit || lists[dropped].readAt < limit {
            bytes -= lists[dropped].ownBytes + lists[dropped].unsharedBytes
            dropped += 1
        }
        lists.removeFirst(dropped)
    }

    /// False for a moment whose list was dropped and only its counts are left.
    public func hasList(of moment: Moment) -> Bool {
        lists.first.map { $0.moment <= moment.id } ?? false
    }

    /// The list of a moment, to look at. The monitor carries out nothing that
    /// was read from it: it names a connection that never was.
    public func listing(of moment: Moment) -> ServerActivityListing? {
        guard let list = lists.first(where: { $0.moment == moment.id }) else { return nil }
        let sessions = list.records.map { $0.session.aged(by: .seconds(list.readAt.timeIntervalSince($0.readAt))) }
        return ServerActivityListing(
            sessions: sessions, access: list.access, lockWaits: list.lockWaits, readAt: list.readAt, connectionID: UUID()
        )
    }
}
