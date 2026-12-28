import Foundation

/// One session waiting for a lock, and one of those it waits for.
public struct LockWait: Sendable, Equatable {
    public enum Blocker: Hashable, Sendable {
        case session(ServerSessionID)
        /// A transaction prepared for two-phase commit. It belongs to no
        /// session and keeps its locks until somebody commits it or rolls it
        /// back. The name is the server's.
        case prepared(String?)
        case other(String?)
    }

    public let waiter: ServerSessionID
    public let blocker: Blocker
    /// The table the lock is on, when the server says.
    public let object: String?
    /// What is locked: "row", "table", or another word of the engine's.
    public let lock: String
    public internal(set) var age: Duration?
    /// True when the blocker does not hold the lock but waits for it too,
    /// further ahead.
    public let isQueued: Bool

    public init(
        waiter: ServerSessionID, blocker: Blocker, object: String? = nil, lock: String = "row", age: Duration? = nil,
        isQueued: Bool = false
    ) {
        self.waiter = waiter
        self.blocker = blocker
        self.object = object
        self.lock = lock
        self.age = age
        self.isQueued = isQueued
    }
}

/// What is off on a server of the MySQL family that does not report who holds
/// a table. BerryDB turns neither on.
public enum TableLockSwitch: String, Sendable, CaseIterable {
    /// The performance schema, which only a start of the server turns on, and
    /// with it the instrument
    /// (https://mariadb.com/kb/en/performance-schema-overview/).
    case performanceSchema = "performance_schema"
    /// Only the instrument for these locks
    /// (https://mariadb.com/kb/en/performance-schema-metadata_locks-table/).
    /// Turned on, it does not record the locks that sessions already hold
    /// (`pfs_create_metadata_lock_vc` in
    /// https://github.com/mysql/mysql-server/blob/8.4/storage/perfschema/pfs.cc).
    case instrument

    /// What an administrator runs to turn it on. Nil where no statement does.
    public var remedy: String? {
        self == .instrument
            ? "UPDATE performance_schema.setup_instruments SET ENABLED = 'YES' WHERE NAME = 'wait/lock/metadata/sql/mdl';" : nil
    }
}

/// Who waits for whom, as far as the server told.
public struct LockWaits: Sendable, Equatable {
    public var waits: [LockWait]
    /// The privilege without which the server does not say who blocks.
    public var missingPrivilege: String?
    /// True when the server does not report who holds a table that others
    /// want to read or change.
    public var omitsTableLocks: Bool
    /// What would have to be turned on for that, when the server told.
    public var tableLockSwitch: TableLockSwitch?
    /// False when the server refused the read, or did not answer in time.
    public var isRead: Bool

    public init(
        _ waits: [LockWait] = [], missingPrivilege: String? = nil, omitsTableLocks: Bool = false,
        tableLockSwitch: TableLockSwitch? = nil, isRead: Bool = true
    ) {
        self.tableLockSwitch = tableLockSwitch
        self.waits = waits
        self.missingPrivilege = missingPrivilege
        self.omitsTableLocks = omitsTableLocks
        self.isRead = isRead
    }

    /// The same waits, had they gone on for `time` more.
    public func aged(by time: Duration) -> LockWaits {
        var later = self
        for index in later.waits.indices { later.waits[index].age = waits[index].age.map { $0 + time } }
        return later
    }
}

/// Where an engine says who waits for whom.
///
/// The statements have the columns `waiter`, `blocker`, `kind` ("session",
/// "prepared", "other"), `blocker_name`, `object`, `lock`, `wait_seconds` and
/// `queued`, see `LockWait`. A row of the kind "uncovered" says that the
/// server does not record these waits, and its `blocker_name` is the
/// `TableLockSwitch` that is off.
public struct LockWaitSource: Sendable {
    /// Tried in order until the server knows one.
    public let statements: [String]
    /// The privilege the statements need, and the errors that say so.
    public let privilege: String?
    public let refusals: Set<Int32>
    /// Asked after a refusal. A row in its answer says that the server
    /// records none of these waits, so that no privilege would show them. Its
    /// `blocker_name` is the `TableLockSwitch` that is off.
    public let unrecorded: String?

    public init(_ statements: [String], privilege: String? = nil, refusals: Set<Int32> = [], unrecorded: String? = nil) {
        self.statements = statements
        self.privilege = privilege
        self.refusals = refusals
        self.unrecorded = unrecorded
    }
}

extension DialectActivityProvider {
    /// Read only while a listed session waits for a lock, since the servers
    /// gather this from their lock tables.
    public func lockWaits(_ querying: any ActivityQuerying) async -> LockWaits {
        var result = LockWaits(isRead: false)
        for source in dialect.activity?.lockWaits ?? [] {
            // A refusal counts only when no statement of the source answered:
            // the next one reads other tables, which the login may see.
            var isRefused = false
            for statement in source.statements {
                do {
                    for row in try await querying.rows(statement).records {
                        if row.text("kind") == "uncovered" {
                            result.omitsTableLocks = true
                            result.tableLockSwitch = row.text("blocker_name").flatMap(TableLockSwitch.init)
                        } else if let wait = Self.lockWait(row) {
                            result.waits.append(wait)
                        }
                    }
                    result.isRead = true
                    isRefused = false
                    break
                } catch DriverError.queryFailed(_, let code?, _) where source.refusals.contains(code) {
                    isRefused = true
                } catch {
                    if Task.isCancelled { return result }
                }
            }
            guard isRefused else { continue }
            if let probe = source.unrecorded, let answer = try? await querying.rows(probe), !answer.rows.isEmpty {
                result.omitsTableLocks = true
                result.tableLockSwitch = answer.records.first?.text("blocker_name").flatMap(TableLockSwitch.init)
                result.isRead = true
            } else {
                result.missingPrivilege = source.privilege
            }
        }
        return result
    }

    private static func lockWait(_ row: ActivityRecord) -> LockWait? {
        guard let waiter = row.text("waiter") else { return nil }
        let blocker: LockWait.Blocker
        switch row.text("kind") {
        case "prepared": blocker = .prepared(row.text("blocker_name"))
        case "other": blocker = .other(row.text("blocker_name"))
        default:
            guard let id = row.text("blocker"), id != waiter else { return nil }
            blocker = .session(ServerSessionID(text: id))
        }
        return LockWait(
            waiter: ServerSessionID(text: waiter), blocker: blocker, object: row.text("object"),
            lock: row.text("lock") ?? "", age: row.number("wait_seconds").flatMap { Duration(serverSeconds: max(0, $0)) },
            isQueued: row.number("queued") == 1
        )
    }
}
