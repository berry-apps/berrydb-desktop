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
    /// A `$1` in the statement, for which PostgreSQL needs a value to plan it.
    let parameter: String?
    /// The statement has parameters, and the plan is not the one for their
    /// values: SQL Server plans no statement with values apart from it.
    private(set) var isForAnyValue = false
    /// Whether the statement asks for a plan by itself, which cannot be
    /// planned again.
    let isExplain: Bool
    /// Whether the statement begins like one that has a plan.
    let canHavePlan: Bool
    /// Nil until the plan has arrived and was read.
    var reading: Reading?

    /// A plan that was read, with everything a view needs of it, so that
    /// drawing does not work anything out again.
    enum Reading: Sendable {
        case plan(PlanSummary, PlanOutline)
        case noSteps
        case unreadable(isTooLarge: Bool)
        /// The user stopped it or closed the tab.
        case stopped
    }

    init(statement: String, session: Session, missingRowLimit: Int? = nil, requestedAt: Date = Date()) {
        self.statement = statement
        engineName = session.driverDisplayName
        connectionName = session.displayName
        self.missingRowLimit = missingRowLimit
        self.requestedAt = requestedAt
        isExplain = PlanReader.isExplain(statement, driver: session.config.driver)
        canHavePlan = SQLExplain.opensPlannedStatement(statement, driver: session.config.driver)
        parameter = session.config.driver == .postgres ? PlanReader.parameter(in: statement) : nil
        isForAnyValue = session.config.driver == .sqlserver
            && !StatementParameters.uses(in: statement, driver: .sqlserver).isEmpty
    }

    /// Advice above the reason why there is no plan, when there is some.
    func failureTitle(for message: String) -> String? {
        // A connection that was lost says nothing about the parameter. The
        // word is much the same in most languages a server answers in.
        let folded = message.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        if let parameter, folded.contains("param") {
            return L("This statement has parameters such as \(parameter). Replace them with values to see its plan.")
        }
        // PostgreSQL 16 and 19 call `EXPLAIN VACUUM` a syntax error. A first
        // word that is misspelled looks the same from here, so the title
        // holds for both.
        if !isExplain, !canHavePlan, folded.contains("syntax") {
            return L("Only statements such as SELECT, INSERT, UPDATE and DELETE have a plan.")
        }
        return isExplain
            ? L("This text already starts with EXPLAIN. Run it as it is, or take that part out.") : nil
    }

    /// Reads `raw` away from the main thread: a plan can have thousands of
    /// steps and the list of tables many thousands of names. Cancelled with
    /// the task that asks.
    static func read(
        _ raw: RawPlan, statement: String, objects: [SchemaObject], schema: PlanSchema = PlanSchema(),
        driver: DriverID
    ) async -> Reading {
        let work = Task.detached(priority: .userInitiated) { () -> Reading in
            if Task.isCancelled { return .stopped }
            switch PlanReader.read(
                raw, statement: statement, objects: objects, schema: schema, driver: driver
            ) {
            case .plan(let graph, let summary):
                return Task.isCancelled
                    ? .stopped : .plan(summary, PlanOutline(graph, marksHeaviest: summary.marksHeaviest))
            case .noSteps: return .noSteps
            case .unreadable(.cancelled): return .stopped
            case .unreadable(let failure): return .unreadable(isTooLarge: failure == .tooLarge)
            case nil: return .unreadable(isTooLarge: false)
            }
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}
