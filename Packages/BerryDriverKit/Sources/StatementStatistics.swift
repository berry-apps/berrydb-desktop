import Foundation

/// By what a list of statements is sorted. The server sorts, so that the first
/// ones of the whole list come and not of a part of it.
public enum StatementOrder: String, CaseIterable, Sendable {
    /// The time of all runs together.
    case total = "seconds"
    case runs
    case average
    /// The rows of all runs together.
    case rows = "row_total"

    /// The column that `StatementStatisticsSQL.lists` gives it.
    var column: String { rawValue }
}

/// What is asked of a server's record of its statements.
public struct StatementRequest: Sendable, Equatable {
    /// The database the session works in.
    public var database: String
    /// The schema that holds the record, and its version, as the check found
    /// them.
    public var schema: String?
    public var version: String?
    public var order = StatementOrder.total
    public var isAscending = false
    public var limit = 100

    public init(database: String) { self.database = database }

    /// Statements that are alike in it keep one order from read to read.
    package var ordering: String { "\(order.column) \(isAscending ? "ASC" : "DESC"), id" }

    /// Whether `version` is at least this one. False when it is not known.
    package func isAtLeast(_ major: Int, _ minor: Int) -> Bool {
        let numbers = (version ?? "").split(separator: ".").prefix(2).compactMap { Int($0) }
        return numbers.count == 2 && (numbers[0], numbers[1]) >= (major, minor)
    }
}

/// Why a server has no record of its statements to read.
public enum StatementSourceState: String, Sendable, CaseIterable {
    /// There is one.
    case recording
    /// It is there and takes no new runs.
    case paused
    /// The part of the server that keeps it is not loaded.
    case notLoaded = "not_loaded"
    /// It is loaded, and the database does not have what shows it.
    case notInstalled = "not_installed"
    case off
    /// The server is set to count, and not to group what it counts.
    case notGrouped = "not_grouped"
    /// The database is one of the server's own, which it keeps none for.
    case systemDatabase = "system_database"
    case needsNewerServer = "needs_newer_server"
    /// The login may not read it.
    case needsPrivilege = "needs_privilege"
}

/// Where an engine records what its statements cost, by statements that only
/// read. Nothing here turns a record on: that is for the owner of the server.
public struct StatementStatisticsSQL: Sendable {
    /// Where the plan of a listed statement comes from.
    public enum Plan: Sendable {
        /// The server plans the listed text.
        case ofText
        /// The server plans one of the statements that it counted together,
        /// which it kept with its values.
        case ofSample
        /// The server kept the plan. The statement gives it in one cell.
        case stored(PlanFormat, @Sendable (_ id: String, _ database: String) -> String?)
    }

    /// As the vendor calls the record.
    public let name: String
    /// The vendor's page about it, for the version that the check found.
    public let documentation: @Sendable (_ version: String?) -> URL
    /// Each has one row with `state`, a `StatementSourceState`, and may have
    /// `login`, `view_needs`, `schema_name`, `version` and `is_full`, 1 where the
    /// record takes no new runs for want of room. They are read in order until
    /// one says something other than `recording`.
    public let checks: @Sendable (_ database: String) -> [String]
    /// Statements with the columns `id`, `statement`, `db`, `login`, `runs`,
    /// `seconds`, `average`, `row_total`, `entries`, which is how many there
    /// are in all, `since` in seconds since 1970, `sample`, `is_sample_cut`
    /// and `quotes_are_names`, 0 where `"a"` is a text. A server that counts
    /// some statements only together says so in each row with `rest_runs`,
    /// `rest_seconds` and `rest_rows`. They are tried in order until the
    /// server knows one.
    public let lists: @Sendable (StatementRequest) -> [String]
    /// The errors that say that the server does not know a list or a check,
    /// and that the login may not read it.
    public let unknown: Set<Int32>
    public let refusals: Set<Int32>
    /// What the login needs in order to read it at all.
    public let privilege: String
    /// What the owner of the server runs to have it, by what is missing. Nil
    /// where no single statement does it.
    public let remedy: @Sendable (StatementSourceState, _ database: String) -> String?
    /// The statement that gives a login a privilege.
    public let grant: @Sendable (_ privilege: String, _ login: String, _ database: String) -> String?
    public let plan: Plan

    public init(
        name: String, documentation: @escaping @Sendable (_ version: String?) -> URL,
        checks: @escaping @Sendable (_ database: String) -> [String], lists: @escaping @Sendable (StatementRequest) -> [String],
        unknown: Set<Int32> = [], refusals: Set<Int32> = [], privilege: String,
        remedy: @escaping @Sendable (StatementSourceState, _ database: String) -> String?,
        grant: @escaping @Sendable (_ privilege: String, _ login: String, _ database: String) -> String?, plan: Plan
    ) {
        self.name = name
        self.documentation = documentation
        self.checks = checks
        self.lists = lists
        self.unknown = unknown
        self.refusals = refusals
        self.privilege = privilege
        self.remedy = remedy
        self.grant = grant
        self.plan = plan
    }
}
