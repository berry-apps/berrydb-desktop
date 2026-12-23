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
        case plan(PlanSummary, PlanOutline)
        case noSteps
        case unreadable(isTooLarge: Bool)
        /// Given up, since the tab was told to stop.
        case stopped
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
        _ raw: RawPlan, statement: String, objects: [SchemaObject], schema: PlanSchema = PlanSchema(),
        driver: DriverID
    ) async -> Reading {
        // A detached task does not end with the one that waits for it.
        let work = Task.detached(priority: .userInitiated) { () -> Reading in
            switch PlanReader.read(
                raw, statement: statement, objects: objects, schema: schema, driver: driver
            ) {
            case .plan(let graph, let summary): .plan(summary, PlanOutline(graph))
            case .noSteps: .noSteps
            case .unreadable(.cancelled): .stopped
            case .unreadable(let failure): .unreadable(isTooLarge: failure == .tooLarge)
            case nil: .unreadable(isTooLarge: false)
            }
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}
