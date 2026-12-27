import Foundation
import GRDB

/// One executed statement
/// Privacy: per-profile recording can be disabled; a one-tap "clear all"
/// wipes the table.
public struct QueryHistoryEntry: Identifiable, Codable, Sendable {
    public var id: UUID
    public var profileID: UUID?
    public var sql: String
    public var startedAt: Date
    public var durationMS: Int
    /// "success" | "failed" | "cancelled" | "not_sent" | "unconfirmed"
    public var status: String
    public var rowCount: Int?
    public var errorMessage: String?
    /// The database the statement ran in. Nil when it was not known, on an
    /// engine without databases, and in an entry of an earlier version.
    public var databaseName: String?
    /// The session it ran in.
    public var sessionID: UUID?
    /// Whether what the statement did was saved. Nil when that is not known,
    /// as in an entry of an earlier version.
    public var transactionState: TransactionState?
    /// When the transaction ended that was open as the statement ran, or when
    /// a part of it was undone. `transactionState` is nil in the second case,
    /// and where the COMMIT got no answer: the end is not known.
    public var settledAt: Date?

    /// Whether nothing says how the statement ended: it was stopped, or its
    /// connection was lost, once it was sent. The server can have finished it
    /// later.
    public var hasUnknownEnd: Bool {
        status == "unconfirmed" || status == "failed" && transactionState == .open
    }

    /// Whether others can have seen first at `start` or later what the
    /// statement did. What ran in a transaction shows once that is saved.
    /// `BerryStore.statementsSQL` has the same conditions.
    public func canShow(since start: Date) -> Bool {
        if startedAt.addingTimeInterval(Double(durationMS) / 1000) >= start { return true }
        guard startedAt >= start.addingTimeInterval(-BerryStore.unknownEndReach) else { return false }
        if hasUnknownEnd || transactionState == .open { return true }
        guard let settledAt else { return false }
        return transactionState == nil || settledAt >= start
    }

    public enum TransactionState: String, Codable, Sendable {
        case saved, undone
        /// Its transaction had not ended when it was last heard of.
        case open
    }

    public init(
        id: UUID = UUID(),
        profileID: UUID?,
        sql: String,
        startedAt: Date,
        durationMS: Int,
        status: String,
        rowCount: Int? = nil,
        errorMessage: String? = nil,
        databaseName: String? = nil,
        sessionID: UUID? = nil,
        transactionState: TransactionState? = nil,
        settledAt: Date? = nil
    ) {
        self.id = id
        self.profileID = profileID
        self.sql = sql
        self.startedAt = startedAt
        self.durationMS = durationMS
        self.status = status
        self.rowCount = rowCount
        self.errorMessage = errorMessage
        self.databaseName = databaseName
        self.sessionID = sessionID
        self.transactionState = transactionState
        self.settledAt = settledAt
    }
}

extension QueryHistoryEntry: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "query_history"
}

/// Lightweight schema snapshot — the Digital Twin seed
/// object list + digest per refresh; consecutive
/// identical digests are skipped so the store only grows on real change.
public struct SchemaSnapshotRecord: Identifiable, Codable, Sendable {
    public var id: UUID
    public var profileID: UUID?
    public var takenAt: Date
    /// SHA-256 of the normalized payload — dedupe key.
    public var digest: String
    /// JSON: [{kind, name, database}] — compact by design; richer harvests
 /// (columns, stats) arrive with V1.5.
    public var payload: String

    public init(id: UUID = UUID(), profileID: UUID?, takenAt: Date, digest: String, payload: String) {
        self.id = id
        self.profileID = profileID
        self.takenAt = takenAt
        self.digest = digest
        self.payload = payload
    }
}

extension SchemaSnapshotRecord: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "schema_snapshot"
}

/// Unsaved editor tab content, restored on reconnect.
/// The record id IS the EditorDocument id, so save/restore round-trips 1:1.
public struct EditorSessionRecord: Identifiable, Codable, Sendable {
    public var id: UUID
    public var profileID: UUID?
    public var title: String
    /// Empty when the text is in `sealedText`.
    public var text: String
    /// The encrypted text of a tab that holds a password: `sealText(key:)`.
    public var sealedText: Data?
    public var updatedAt: Date
    /// Carries `EditorDocument.savedQueryID`/`artifactID` across a restart
    /// (v25) — without these, a restored tab loses its link and reopening the
    /// same saved query/artifact later creates a duplicate tab instead of
    /// focusing the restored one.
    public var savedQueryID: UUID?
    public var artifactID: UUID?
    /// The automatic row limit of the tab, 0 for none. Nil in a record from
    /// before v70.
    public var rowLimit: Int?
    /// The database of the window the text was typed in, when it is another
    /// one than the connection's own.
    public var databaseName: String?

    public init(
        id: UUID, profileID: UUID?, title: String, text: String, updatedAt: Date = Date(),
        savedQueryID: UUID? = nil, artifactID: UUID? = nil, rowLimit: Int? = nil, databaseName: String? = nil
    ) {
        self.id = id
        self.profileID = profileID
        self.title = title
        self.text = text
        self.updatedAt = updatedAt
        self.savedQueryID = savedQueryID
        self.artifactID = artifactID
        self.rowLimit = rowLimit
        self.databaseName = databaseName
    }
}

extension EditorSessionRecord: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "editor_session"
}
