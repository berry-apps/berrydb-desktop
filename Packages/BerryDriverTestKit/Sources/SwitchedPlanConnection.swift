import BerryDriverKit
import Foundation

/// Stands in for a SQL Server connection where the plan of a statement is
/// asked for: records every batch, and fails those that contain one of
/// `failing`. It runs `PlanSteps` by the same rules as the driver, and is
/// broken after a cleanup that failed.
public actor SwitchedPlanConnection: PlanCapturing, TransactionStateReporting, CurrentDatabaseAnnouncing {
    /// The one cell of the plan it answers with when it is given no other.
    public static let planXML = "<ShowPlanXML/>"

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [String] = []
        private var transaction = ServerTransactionState.none
        private var currentDatabase: String?

        private var closed = false

        var batches: [String] { lock.withLock { sent } }
        var isClosed: Bool { lock.withLock { closed } }
        func close() { lock.withLock { closed = true } }
        func append(_ batch: String) { lock.withLock { sent.append(batch) } }
        var transactionState: ServerTransactionState {
            get { lock.withLock { transaction } }
            set { lock.withLock { transaction = newValue } }
        }
        var database: String? {
            get { lock.withLock { currentDatabase } }
            set { lock.withLock { currentDatabase = newValue } }
        }
    }

    public nonisolated let id = UUID()
    private nonisolated let state = State()
    private let plan: String
    private let failing: [String]
    private let leavesOutValues: Bool
    private let hold: (@Sendable (String) async -> Void)?
    private var isBroken = false

    /// `hold` is awaited before the first batch of a plan and before each
    /// statement. `database` is the current database until `setDatabase`
    /// succeeds; with nil the connection does not say which one it is.
    /// `leavesOutValues` is what it says of a plan that was asked for with
    /// values.
    public init(
        plan: String = SwitchedPlanConnection.planXML, failing: [String] = [], database: String? = nil,
        leavesOutValues: Bool = false,
        hold: (@Sendable (String) async -> Void)? = nil
    ) {
        self.plan = plan
        self.failing = failing
        self.leavesOutValues = leavesOutValues
        self.hold = hold
        state.database = database
    }

    public nonisolated var announcedDatabase: String? { state.database }

    /// Every batch sent, in order.
    public nonisolated var batches: [String] { state.batches }

    /// What `serverTransactionState` answers.
    public nonisolated func reportTransactionState(_ answer: ServerTransactionState) { state.transactionState = answer }

    public func capturePlan(_ steps: PlanSteps, in database: String?) async throws -> RawPlan {
        await hold?(steps.plan)
        guard !isBroken else { throw DriverError.notConnected }
        guard !Task.isCancelled else { throw DriverError.cancelled }
        if let database, let current = state.database, current != database {
            throw DriverError.databaseChanged(expected: database, current: current)
        }
        do {
            return try steps.run(command: { try send($0) }) { statement in
                try send(statement)
                var answer = RawPlan(
                    format: steps.format, columns: [ColumnMeta(name: "plan", declaredType: "text")],
                    rows: [[.text(plan)]]
                )
                answer.leavesOutValues = leavesOutValues && !steps.binding.isEmpty
                return answer
            }
        } catch let error as PlanCleanupFailed {
            isBroken = true
            throw error
        }
    }

    private func send(_ batch: String) throws {
        state.append(batch)
        if failing.contains(where: batch.contains) { throw DriverError.queryFailed(message: "refused", code: nil) }
    }

    public nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.run(sql)
                    continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(_ sql: String) async throws {
        await hold?(sql)
        guard !isBroken else { throw DriverError.notConnected }
        try send(sql)
    }

    public func serverTransactionState() async -> ServerTransactionState { state.transactionState }
    public nonisolated func cancelCurrentQuery() {}
    public func setDatabase(_ name: String) async throws {
        try send("USE \(name)")
        state.database = name
    }
    public nonisolated var introspector: any Introspector { fatalError("A plan reads no catalog.") }
    public func ping() async -> Bool { !isBroken }
    public func close() async {
        isBroken = true
        state.close()
    }

    public nonisolated var isClosed: Bool { state.isClosed }
}
