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
    /// The statement was sent with values and the server planned it without
    /// them (`RawPlan.leavesOutValues`).
    var isForAnyValue = false
    /// Whether the statement was sent with values for its parameters.
    var isGivenValues = false
    /// Whether the server wrote such values into the plan, which is not
    /// stored then.
    var holdsParameterValues: Bool { isGivenValues && !isForAnyValue }
    /// Whether `statement` is the query of a write that has no plan of its own
    /// on this connection (`ReadOfWrite`).
    var standsForWrite = false
    /// Whether the statement asks for a plan by itself, which cannot be
    /// planned again.
    let isExplain: Bool
    /// Whether the statement begins like one that has a plan.
    let canHavePlan: Bool
    /// What is being waited for.
    var work = Work.planning
    /// How the plan came about, where `PlanOutline.kind` does not say it.
    var kind: String?
    /// Nil until the plan has arrived and was read.
    var reading: Reading?
    /// The plan to save and to compare, once it was read.
    var kept: KeptPlan?
    /// What is not known about the changes of the statement that was measured.
    var warning: MeasurementNotice?
    /// Whether the statement failed while it was measured, and the server
    /// confirmed the rollback.
    var isRolledBack = false
    /// Whether measuring the statement is offered here.
    var canBeMeasured = false

    enum Work: Equatable {
        case planning
        /// The statement itself runs.
        case measuring
        /// It is over, or was told to end, and the server puts back what it
        /// changed.
        case undoing(isWrite: Bool)
    }

    /// A plan that was read, with everything a view needs of it, so that
    /// drawing does not work anything out again.
    enum Reading: Sendable {
        case plan(PlanSummary, PlanOutline)
        case noSteps
        case unreadable(isTooLarge: Bool)
        /// The user stopped it or closed the tab.
        case stopped
        /// The statement was to be measured, and there is no plan.
        case notMeasured(MeasurementNotice)
    }

    /// Above a plan that is there, as steps or as the server sent it.
    var substituteNotice: MeasurementNotice? {
        guard standsForWrite else { return nil }
        switch reading {
        case .plan?, .unreadable?: return MeasurementNotice(plannedByQuery: engineName)
        default: return nil
        }
    }

    /// The steps, once they were read.
    var outline: PlanOutline? { if case .plan(_, let outline)? = reading { outline } else { nil } }

    init(statement: String, session: Session, missingRowLimit: Int? = nil, requestedAt: Date = Date()) {
        self.statement = statement
        engineName = session.driverDisplayName
        connectionName = session.displayName
        self.missingRowLimit = missingRowLimit
        self.requestedAt = requestedAt
        isExplain = PlanReader.isExplain(statement, driver: session.config.driver)
        canHavePlan = SQLExplain.opensPlannedStatement(statement, driver: session.config.driver)
        parameter = session.config.driver == .postgres ? PlanReader.parameter(in: statement) : nil
    }

    /// Of a query to a document store.
    init(statement: String, session: DataSourceSession) {
        self.statement = statement
        engineName = session.driverDisplayName
        connectionName = session.displayName
        requestedAt = Date()
        missingRowLimit = nil
        parameter = nil
        isExplain = false
        canHavePlan = true
    }

    /// A plan that was kept, away from its session.
    init(_ kept: KeptPlan, statement: String, connectionName: String) {
        self.statement = statement
        engineName = kept.engine.rawValue
        self.connectionName = connectionName
        requestedAt = kept.takenAt ?? .distantPast
        missingRowLimit = nil
        parameter = nil
        isExplain = false
        canHavePlan = true
        standsForWrite = kept.standsForWrite == true
        self.kept = kept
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
    /// the task that asks. `tables` looks up what the plan leaves out about the
    /// tables it reads whole.
    static func read(
        _ raw: RawPlan, statement: String, objects: [SchemaObject], schema: PlanSchema = PlanSchema(),
        driver: DriverID, tables: @escaping @Sendable (PlanGraph) async -> [Int: PlanSchema.Table] = { _ in [:] }
    ) async -> Reading {
        let work = Task.detached(priority: .userInitiated) { () -> Reading in
            if Task.isCancelled { return .stopped }
            switch PlanReader.read(
                raw, statement: statement, objects: objects, schema: schema, driver: driver
            ) {
            case .plan(let graph, var summary):
                let findings = PlanFindings.make(
                    of: graph, statement: statement, tables: await tables(graph), driver: driver
                )
                // It says the same with the rows of the table.
                if findings.suggestsIndex(on: summary.advice?.table) { summary.advice = nil }
                return Task.isCancelled
                    ? .stopped : .plan(summary, PlanOutline(graph, marksHeaviest: summary.marksHeaviest, findings: findings))
            case .noSteps: return .noSteps
            case .unreadable(.cancelled): return .stopped
            case .unreadable(let failure): return .unreadable(isTooLarge: failure == .tooLarge)
            case nil: return .unreadable(isTooLarge: false)
            }
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}
