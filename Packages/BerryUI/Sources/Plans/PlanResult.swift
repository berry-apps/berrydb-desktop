import BerryCore
import BerryDriverKit
import Foundation

/// The plan in a result tab, from the moment it is asked for. The rows of the
/// server stay in the result's buffer, which also tells whether the plan is
/// still waited for, was stopped or failed.
struct PlanResult {
    /// The statement that was planned.
    let statement: String
    let engineName: String
    let connectionName: String
    let requestedAt: Date
    /// The row limit that running the statement would add and the plan does
    /// not have.
    let missingRowLimit: Int?
    /// Nil until the plan has arrived and was read.
    var reading: Reading?

    /// A plan that was read, with everything a view needs of it, so that
    /// drawing does not work anything out again.
    enum Reading: Sendable {
        case plan(PlanSummary, tree: [PlanNode])
        case noSteps
        case unreadable
    }

    init(statement: String, session: Session, missingRowLimit: Int? = nil, requestedAt: Date = Date()) {
        self.statement = statement
        engineName = session.driverDisplayName
        connectionName = session.displayName
        self.missingRowLimit = missingRowLimit
        self.requestedAt = requestedAt
    }

    /// Reads `raw` away from the main thread: a plan can have thousands of
    /// steps and the list of tables many thousands of names.
    static func read(
        _ raw: RawPlan, statement: String, objects: [SchemaObject], driver: DriverID
    ) async -> Reading {
        await Task.detached(priority: .userInitiated) {
            switch PlanReader.read(raw, statement: statement, objects: objects, driver: driver) {
            case .plan(let graph, let summary): .plan(summary, tree: tree(of: graph))
            case .noSteps: .noSteps
            case .unreadable, nil: .unreadable
            }
        }.value
    }

    private static func tree(of graph: PlanGraph) -> [PlanNode] {
        var children: [[PlanNode]] = Array(repeating: [], count: graph.steps.count)
        var roots: [PlanNode] = []
        // Every step comes after its parent, so from the end a step is
        // complete when it is reached.
        for step in graph.steps.reversed() {
            let node = PlanNode(id: step.id, text: step.nativeName, children: children[step.id].reversed())
            if let parent = step.parent { children[parent].append(node) } else { roots.append(node) }
        }
        return roots.reversed()
    }
}
