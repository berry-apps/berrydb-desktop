import BerryStore
import Foundation

/// The schema a connection is meant to have, and how the last check of the
/// connection against it ended. The schema itself is read on its own, since
/// it can be large (`SchemaBaselines.schema(of:)`).
public struct SchemaBaseline: Sendable, Equatable, Identifiable {
    /// Where the schema was taken from. It is a copy: what happens there
    /// later does not change the baseline.
    public enum Source: Codable, Sendable, Equatable {
        /// The connection itself, when it was pinned.
        case now
        /// The history of the connection.
        case recorded
        case file(name: String)
        case connection(name: String)
    }

    /// A difference that somebody called intended.
    public struct Accepted: Codable, Sendable, Hashable {
        public let database: String?
        public let name: String
        public let kind: String
        /// What the object was when it was accepted: another change of it is
        /// a difference again.
        public let mark: String

        public init(_ key: SchemaObjectKey, mark: String) {
            (database, name, kind) = (key.database, key.name, key.kind)
            self.mark = mark
        }

        public var key: SchemaObjectKey { SchemaObjectKey(database: database, name: name, kind: kind) }
    }

    /// Why a check cannot say that nothing else differs.
    public enum Problem: Codable, Sendable, Equatable {
        /// The schema was not read, and nothing was compared. A
        /// `HarvestErrorCode`.
        case failed(code: String)
        /// So many tables and views of the baseline were not read in full.
        case notRead(Int)
        /// These schemas of the baseline are not recorded any more.
        case schemas([String])
        /// The account does not see everything any more, and a server leaves
        /// out what it does not show.
        case rights
        /// The connection has a server of another engine by now.
        case engine
        /// The account never saw everything, and so many tables and views of
        /// the baseline are not listed to it. They were dropped, or the
        /// account lost its right to them.
        case hidden(Int)
        /// The pinned schema could not be read.
        case unreadable
        /// The recorded schema could not be read or compared.
        case notCompared
    }

    public struct Check: Codable, Sendable, Equatable {
        /// When the schema was read that this is about, or when reading it
        /// failed.
        public var at: Date
        /// The last check that came to its end.
        public var finishedAt: Date?
        /// The tables and views that differ and were not accepted.
        public var counted = 0
        public var accepted = 0
        /// Whether all of it could be compared. Otherwise there can be
        /// differences in what the baseline does not hold.
        public var isSure = true
        public var problem: Problem?
        /// How many readings of the schema were compared with this baseline.
        /// Whoever read a schema notes the number before, and so finds out
        /// whether another reading came first. Dates cannot tell: clocks are
        /// set, and one reading takes longer than another.
        public internal(set) var readings = 0
        /// `SchemaGraphStateRecord.revision` of the recorded schema that was
        /// compared, or nil for one that was read for the check alone.
        var revision: Int?
        /// Whether the account saw everything in a check of this baseline.
        var sawEverything = false

        public init(at: Date) { self.at = at }
    }

    public let id: UUID
    public let profileID: UUID
    public let source: Source
    /// The time whose schema it is.
    public let takenAt: Date
    public let pinnedAt: Date
    public internal(set) var ignored: Set<SchemaComparison.Ignorable>
    public internal(set) var accepted: [Accepted]
    /// Nil before the first one.
    public internal(set) var check: Check?

    /// The number of the reading that the last check compared.
    public var readings: Int { check?.readings ?? 0 }

    /// Throws `SchemaBaselines.Refusal.unreadable` for one that a later
    /// version of the app wrote in a way this one does not know. It is there,
    /// and nobody may take the connection for one without a baseline.
    init(_ record: SchemaBaselineRecord) throws {
        let decoder = JSONDecoder()
        func value<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
            guard let value = try? decoder.decode(type, from: Data(json.utf8)) else { throw SchemaBaselines.Refusal.unreadable }
            return value
        }
        id = record.id
        profileID = record.profileID
        source = try value(Source.self, record.sourceJSON)
        takenAt = record.takenAt
        pinnedAt = record.pinnedAt
        ignored = try value(Set<SchemaComparison.Ignorable>.self, record.settingsJSON)
        accepted = try value([Accepted].self, record.acceptedJSON)
        check = try record.checkJSON.map { try value(Check.self, $0) }
    }

    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
