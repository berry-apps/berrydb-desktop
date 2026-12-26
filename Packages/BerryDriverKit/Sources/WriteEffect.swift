/// What running one operation does to a database, as far as a classifier
/// can tell from its text or its structure. Each driver family classifies
/// its own operations into this vocabulary, and one protection policy in
/// BerryCore decides from it whether to ask before the operation runs, so
/// no classifier needs to know whether a connection is production.
public enum WriteEffect: Hashable, Sendable {
    public enum DataWriteKind: Hashable, Sendable {
        case insert
        case update
        case delete
        case merge
        case replace
    }

    public enum DropKind: Hashable, Sendable {
        case drop
        case truncate
        /// Every key of a database.
        case database
        /// Every key of all databases of a server.
        case server
        /// What the server recorded for whoever looks after it, such as its
        /// slow commands.
        case records
    }

    /// What reaches everyone who uses the server.
    public enum ServerWideKind: Hashable, Sendable {
        /// The server ends, or another one takes over from it.
        case stop
        /// Two databases change places. A second time undoes it.
        case swapDatabases
    }

    /// Returns rows and changes nothing.
    case read
    /// Refreshes the planner's statistics, such as `ANALYZE TABLE`; changes
    /// no rows and no schema.
    case statistics
    /// A read that locks the rows it returns: `FOR UPDATE`, `FOR SHARE`.
    case lockingRead
    /// Changes rows. `hasTopLevelWhere` is true only when a `WHERE` belongs
    /// to the write itself, not to a subquery inside it.
    case dataWrite(DataWriteKind, hasTopLevelWhere: Bool)
    /// Changes a table in a way that loses data: dropping a column, a
    /// constraint, a primary key or a partition.
    case dataLossDDL
    /// Creates or changes schema without losing data.
    case schemaChange
    /// Removes an object or every row of a table.
    case schemaDrop(DropKind)
    /// Grants, revokes, creates or changes an account or its password.
    case privilege
    /// Removes an account: a user, role or login.
    case accountDrop
    /// Ends or cancels another session on the server.
    case sessionControl
    /// Acts on the server outside the rows of a table: copies files, runs
    /// maintenance, takes explicit locks, changes server settings, or calls
    /// a function with side effects.
    case serverSideEffect
    /// Changes what every client of the server finds there.
    case serverWide(ServerWideKind)
    /// Runs code the classifier cannot read: a procedure call or a block.
    case procedural
    case transactionControl
    /// Changes only the current session's settings.
    case sessionState
    /// Not recognised, or text the engine could read in more than one way.
    case unknown
}

/// One operation and its effect, ready for the protection policy.
public struct ClassifiedOperation: Hashable, Sendable {
    public let effect: WriteEffect
    /// The operation as shown in a confirmation, secrets masked.
    public let display: String
    /// The name a typed confirmation asks for, when the operation names
    /// exactly one object, account or session. Nil when it names none or
    /// several; the policy then asks for the database name.
    public let typedName: String?

    public init(effect: WriteEffect, display: String, typedName: String? = nil) {
        self.effect = effect
        self.display = display
        self.typedName = typedName
    }
}
