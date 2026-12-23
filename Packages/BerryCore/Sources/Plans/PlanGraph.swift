import BerryDriverKit

/// One query plan as the app reads it.
public struct PlanGraph: Sendable, Equatable {
    public var kind: PlanKind
    /// Every step before the steps below it, in the order the server sent
    /// them. A plan can have several steps without a parent: SQLite lists the
    /// tables of a join side by side.
    public var steps: [PlanStep]

    public init(kind: PlanKind, steps: [PlanStep]) {
        self.kind = kind
        self.steps = steps
    }
}

public struct PlanStep: Sendable, Equatable, Identifiable {
    /// The position in `PlanGraph.steps`.
    public var id: Int
    public var parent: Int?
    public var depth: Int
    public var operation: PlanOperation
    /// The step as the server wrote it.
    public var nativeName: String
    /// What the step reads; nil for a step that only groups, sorts or
    /// combines others.
    public var object: PlanObject?
    /// The condition an index is searched with, as the server wrote it.
    public var condition: String?
    /// Whether the read can end before it has seen everything, which a plan
    /// does not state.
    public var mayStopEarly: Bool

    public init(
        id: Int, parent: Int?, depth: Int, operation: PlanOperation, nativeName: String,
        object: PlanObject? = nil, condition: String? = nil, mayStopEarly: Bool = false
    ) {
        self.id = id
        self.parent = parent
        self.depth = depth
        self.operation = operation
        self.nativeName = nativeName
        self.object = object
        self.condition = condition
        self.mayStopEarly = mayStopEarly
    }
}

public enum PlanOperation: Sendable, Equatable {
    /// Goes through a table, or a result built earlier, from start to end.
    case fullScan
    /// Goes through an index from start to end. With a partial index that is
    /// not every row of the table.
    case fullIndexScan
    /// Finds rows by an index or the primary key.
    case indexSeek
    /// A search whose plan names no condition, so how much it reads is not
    /// known.
    case searchWithoutCondition
    /// Searches an index that is built for this run and dropped after it.
    case temporaryIndexSeek
    /// Reads a table from start to end to build a filter that skips lookups.
    case filterBuild
    /// Reads through the code of a virtual table, which decides how much it
    /// reads.
    case virtualTable
    /// Sorts, or removes duplicates with a temporary structure.
    case sort
    /// Rows written in the statement itself.
    case constant
    /// Builds a result that other steps read.
    case subquery
    /// Holds steps together and reads nothing itself.
    case group
    /// A step this version of the app does not know.
    case unknown
}

public struct PlanObject: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case table
        /// The result of a view, a common table expression or a subquery.
        case derived
        /// The plan's name for something that could not be matched to a
        /// table.
        case unmatched
    }

    public var kind: Kind
    /// The table's own name, or the plan's where the table is not known.
    public var name: String
    /// The name the plan uses, usually the alias in the statement.
    public var planName: String
    public var index: PlanIndex?

    public init(kind: Kind, name: String, planName: String, index: PlanIndex? = nil) {
        self.kind = kind
        self.name = name
        self.planName = planName
        self.index = index
    }
}

public enum PlanIndex: Sendable, Equatable {
    case primaryKey
    /// `coversTheRead` when the table itself is not read.
    case named(String, coversTheRead: Bool)
    case temporary
}

public enum PlanReading: Sendable, Equatable {
    case plan(PlanGraph, PlanSummary)
    /// The server answered, and its plan has no step.
    case noSteps
    case unreadable(PlanReadFailure)
}

public enum PlanReadFailure: Error, Sendable, Equatable {
    /// A column or value the tree is built from is missing.
    case missing(String)
    /// A step names a parent that is not there, or steps form a circle.
    case brokenTree
    case tooLarge
}
