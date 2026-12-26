import BerryDriverKit

/// One query plan as the app reads it.
public struct PlanGraph: Sendable, Equatable {
    public var kind: PlanKind
    /// Every step before the steps below it, in the order the server sent
    /// them. A plan can have several steps without a parent: SQLite lists the
    /// tables of a join side by side.
    public var steps: [PlanStep]
    /// How the cost or the time is shared out between the steps.
    public var weights: PlanWeighing
    /// What the server told about the plan as a whole, such as the settings
    /// it was made under.
    public var attributes: [PlanAttribute]
    /// How long the statement ran, in milliseconds; nil for a plan that was
    /// not measured.
    public var executionTime: Double?
    /// The triggers that ran. Their time is part of `executionTime` and of no
    /// step.
    public var triggers: [PlanTrigger]
    /// Milliseconds in which all processes together compiled parts of the
    /// statement. It is part of the time of the steps that waited for it
    /// (observed on PostgreSQL 16 and 19).
    public var compileTime: Double?
    /// Milliseconds the server took to make a plan that was measured; nil
    /// where it does not tell.
    public var planningTime: Double?
    /// What the server itself would add, without a promise that it helps.
    public var suggestedIndexes: [PlanSuggestedIndex] = []
    /// Below it no step is worth a look, in the server's own unit.
    var smallCost = PlanStandout.smallCost

    public init(
        kind: PlanKind, steps: [PlanStep], weights: PlanWeighing = .noNumbers, attributes: [PlanAttribute] = [],
        executionTime: Double? = nil, triggers: [PlanTrigger] = [], compileTime: Double? = nil
    ) {
        self.kind = kind
        self.steps = steps
        self.weights = weights
        self.attributes = attributes
        self.executionTime = executionTime
        self.triggers = triggers
        self.compileTime = compileTime
    }
}

/// An index that the server suggests, with its columns in order.
public struct PlanSuggestedIndex: Sendable, Equatable {
    /// By how many percent the server expects the cost to fall.
    public var impact: Double
    public var table: String
    public var columns: [String] = []
    /// Columns that the index would hold but not be searched by.
    public var included: [String] = []
}

/// All runs of one trigger, also of one that checks a foreign key.
public struct PlanTrigger: Sendable, Equatable {
    public var name: String
    /// The constraint it checks.
    public var constraint: String?
    public var table: String?
    public var calls: Double
    /// In milliseconds; nil when the server was told not to look at the clock.
    public var time: Double?
}

/// One thing the server told, under the name it uses.
public struct PlanAttribute: Sendable, Equatable {
    public var name: String
    /// The elements of a list, or the one value. Numbers are the server's own
    /// text, and what is neither a list of values nor a value is JSON.
    public var values: [String]

    public init(name: String, values: [String]) {
        self.name = name
        self.values = values
    }
}

/// The attributes of a step by name.
struct PlanStepValues {
    private var values: [String: String] = [:]

    init(_ attributes: [PlanAttribute]) {
        for attribute in attributes where attribute.values.count == 1 { values[attribute.name] = attribute.values[0] }
    }

    subscript(name: String) -> String? { values[name] }

    func number(_ name: String) -> Double? {
        values[name].flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }
}

/// What the server expects of a step.
public struct PlanEstimate: Sendable, Equatable {
    /// Of one run.
    public var rows: Double
    /// Of one run with the steps below it, in the server's own unit; nil
    /// where it does not state that. SQL Server states it for all runs.
    public var cost: Double?
    public var startupCost: Double
    /// How often the step runs; nil where the plan does not tell.
    public var runs: Double?
    public var costIsOfAllRuns = false
}

/// What the server measured of a step.
public struct PlanMeasurement: Sendable, Equatable {
    /// Of all runs together.
    public var rows: Double
    /// 0 for a step that never ran.
    public var runs: Double
    /// Milliseconds of all runs with the steps below; nil when the server was
    /// told not to look at the clock. Of several processes that ran the step
    /// side by side it is the average.
    public var time: Double?
}

/// How a step belongs to the one above it.
public enum PlanStepRole: Sendable, Hashable {
    case child
    /// The side of a join that is read first.
    case outer
    /// The side of a join that is searched for the rows of the other one.
    case inner
    /// Works a value out once, before it is needed.
    case valueBefore(name: String)
    /// Builds a result that the steps which name it read.
    case sharedResult(name: String)
    /// Works out part of an expression of the step above.
    case expression(name: String)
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
    /// Whether the read can end before it has seen everything, or never
    /// start, which a plan does not state.
    public var mayStopEarly: Bool
    /// Why a full read starts over; nil when it is not known to.
    public var repetition: PlanRepetition?
    /// Whether only an input without rows elsewhere keeps this from going on
    /// to the end. Such a step may stop early as well, but the server's costs
    /// reckon with all of it.
    public var isWholeUnlessEmpty: Bool
    /// Whether the server was told not to use such a step and used it all the
    /// same, for want of another way.
    public var isTurnedOff: Bool
    public var role: PlanStepRole
    public var estimate: PlanEstimate?
    public var measured: PlanMeasurement?
    /// Nil for a step that was not measured, and on servers that tell only the
    /// rows a step gave.
    public var examined: PlanExamined?
    /// Everything the server told about the step, in its order.
    public var attributes: [PlanAttribute]

    public init(
        id: Int, parent: Int?, depth: Int, operation: PlanOperation, nativeName: String,
        object: PlanObject? = nil, condition: String? = nil, mayStopEarly: Bool = false,
        repetition: PlanRepetition? = nil, isWholeUnlessEmpty: Bool = false, isTurnedOff: Bool = false,
        role: PlanStepRole = .child, estimate: PlanEstimate? = nil, measured: PlanMeasurement? = nil, attributes: [PlanAttribute] = []
    ) {
        self.id = id
        self.parent = parent
        self.depth = depth
        self.operation = operation
        self.nativeName = nativeName
        self.object = object
        self.condition = condition
        self.mayStopEarly = mayStopEarly
        self.repetition = repetition
        self.isWholeUnlessEmpty = isWholeUnlessEmpty
        self.isTurnedOff = isTurnedOff
        self.role = role
        self.estimate = estimate
        self.measured = measured
        self.attributes = attributes
    }

    /// What the server told under `name`; the first element of a list.
    public func value(_ name: String) -> String? {
        attributes.first { $0.name == name }?.values.first
    }
}

public enum PlanRepetition: Sendable, Equatable {
    /// Once for each row that is taken from this table.
    case forEachRow(of: String)
    /// Many times, for rows that come from more than one place.
    case manyTimes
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
    /// Rows that the server has before the steps run, or knows there are none
    /// of.
    case settled
    /// Builds a result that other steps read.
    case subquery
    /// Holds steps together and reads nothing itself.
    case group
    /// Fetches the rows that an index search below has noted.
    case notedRows
    /// Reads from another server or through an extension.
    case remote
    case nestedLoop
    case hashJoin
    case mergeJoin
    /// Fills the table in memory that a hash join searches.
    case hash
    case aggregate
    case window
    case limit
    /// Keeps the rows from below, to give them again without reading again.
    case keep
    /// Gives the rows of several steps one after the other.
    case append
    /// Takes the rows from processes that work side by side.
    case gather
    /// Inserts, updates or deletes.
    case modify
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
        /// An index that is searched apart from its table.
        case index
    }

    public var kind: Kind
    /// Nil where the plan does not name one.
    public var schema: String?
    /// The table's own name, or the plan's where the table is not known.
    public var name: String
    /// The name the plan uses, usually the alias in the statement.
    public var planName: String
    public var index: PlanIndex?

    public init(kind: Kind, schema: String? = nil, name: String, planName: String, index: PlanIndex? = nil) {
        self.kind = kind
        self.schema = schema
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
    /// Fewer steps were read than the document has.
    case stepsLost
    /// The text ends too early or is not in the format it should be in.
    case notWellFormed
    case tooLarge
    /// Nobody waits for it any more.
    case cancelled

    static func checkCancellation() throws(PlanReadFailure) {
        if Task.isCancelled { throw .cancelled }
    }
}
