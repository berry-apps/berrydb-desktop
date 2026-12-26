import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// What the Costly Statements tab shows: the server's record of its
/// statements, or what is missing for it, and the plan of one of them. The
/// texts stay here, in memory.
@MainActor
@Observable
final class StatementListModel {
    enum State: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    typealias Load = @MainActor (_ order: StatementOrder, _ isAscending: Bool, _ limit: Int) async throws -> StatementReading
    /// Plans a statement that the listing showed. It does not run for it.
    typealias MakePlan = @MainActor (CostlyStatement, StatementListing) async throws -> (ListedStatementPlan, PlanResult.Reading)

    /// How many statements are read at first.
    nonisolated static let firstLimit = 100
    /// Read More asks for this many times as many.
    nonisolated static let step = 5

    private(set) var state = State.loading
    private(set) var reading: StatementReading?
    private(set) var order = StatementOrder.total
    private(set) var isAscending = false
    private(set) var limit = firstLimit
    var search = "" { didSet { arrange() } }
    var hidesSystem = true { didSet { arrange() } }
    private(set) var shown: [CostlyStatement] = []
    /// How many statements of the list are hidden for being the server's.
    private(set) var hiddenCount = 0
    var selection: CostlyStatement.ID?
    private(set) var plan: Plan?
    let statistics: StatementStatisticsSQL?

    /// The plan of a statement, in place of the list.
    @MainActor
    struct Plan {
        let statement: CostlyStatement
        let buffer = ResultBuffer()
        var result: PlanResult
        var showsOriginal = false
        /// Whether the plan may show values of whoever sent the statement.
        var mayHoldValues = false
    }

    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var planning: Task<Void, Never>?
    @ObservationIgnored private let load: Load
    @ObservationIgnored private let planned: @MainActor (_ statement: String) -> PlanResult
    @ObservationIgnored private let makePlan: MakePlan

    /// `planned` is the plan of a statement that is still waited for.
    init(
        statistics: StatementStatisticsSQL?, load: @escaping Load, planned: @escaping @MainActor (_ statement: String) -> PlanResult,
        makePlan: @escaping MakePlan
    ) {
        self.statistics = statistics
        self.load = load
        self.planned = planned
        self.makePlan = makePlan
    }

    var listing: StatementListing? { if case .listing(let listing) = reading { listing } else { nil } }
    var missing: StatementSourceMissing? { if case .missing(let missing) = reading { missing } else { nil } }
    var selected: CostlyStatement? { shown.first { $0.id == selection } }

    /// Whether the server has more statements than were read. A read that
    /// failed leaves the old list, with its limit.
    var hasMore: Bool { listing.map { $0.available > $0.request.limit } ?? false }

    // MARK: Reading

    /// Reads the list again. While a read runs, a second one would wait
    /// behind it on the same connection, so the newest wish is read after it.
    func reload() {
        guard loading == nil else {
            isOutdated = true
            return
        }
        state = .loading
        loading = Task {
            repeat {
                isOutdated = false
                do {
                    let reading = try await load(order, isAscending, limit)
                    guard !Task.isCancelled else { return }
                    guard !isOutdated else { continue }
                    let old = selected
                    self.reading = reading
                    selection = old.flatMap { old in listing?.statements.first { $0.isSame(as: old) }?.id }
                    arrange()
                    state = .loaded
                } catch {
                    guard !Task.isCancelled else { return }
                    state = .failed(error.localizedDescription)
                }
            } while isOutdated
            loading = nil
        }
    }

    /// For a tab that comes to the front, also while its first read runs.
    func loadIfNeeded() {
        if reading == nil, loading == nil { reload() }
    }

    @ObservationIgnored private var isOutdated = false

    /// The server sorts, since the first statements by another column can be
    /// ones that were not read.
    func sort(by order: StatementOrder, isAscending: Bool) {
        guard (order, isAscending) != (self.order, self.isAscending) else { return }
        (self.order, self.isAscending) = (order, isAscending)
        reload()
    }

    func readMore() {
        limit = (listing?.request.limit ?? Self.firstLimit) * Self.step
        reload()
    }

    func waitForLoad() async { await loading?.value }

    private func arrange() {
        let all = listing?.statements ?? []
        let words = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = hidesSystem ? all.filter { !$0.isSystem } : all
        hiddenCount = all.count - visible.count
        shown = words.isEmpty ? visible : visible.filter { $0.text.localizedCaseInsensitiveContains(words) }
    }

    /// For a tab that closes.
    func close() {
        loading?.cancel()
        loading = nil
        closePlan()
    }

    // MARK: Plan

    /// Shows the plan of `statement`, which does not run for it.
    func showPlan(of statement: CostlyStatement) {
        guard let listing else { return }
        closePlan()
        let plan = Plan(statement: statement, result: planned(statement.text))
        self.plan = plan
        planning = Task { [weak self, makePlan] in
            do {
                let (made, reading) = try await makePlan(statement, listing)
                guard !Task.isCancelled else { return }
                let raw = made.raw
                self?.plan?.mayHoldValues = made.mayHoldValues
                plan.buffer.consume(AsyncThrowingStream { continuation in
                    continuation.yield(.columns(raw.columns))
                    continuation.yield(.rows(raw.rows))
                    continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: raw.duration)))
                    continuation.finish()
                })
                await plan.buffer.waitUntilFinished()
                // Another plan can have been opened meanwhile.
                guard !Task.isCancelled else { return }
                self?.plan?.result.reading = reading
            } catch {
                guard !Task.isCancelled else { return }
                let reason = StatementListText.refusal(error).map { Refusal(errorDescription: $0) as any Error }
                plan.buffer.consume(AsyncThrowingStream { $0.finish(throwing: reason ?? error) })
            }
        }
    }

    private struct Refusal: LocalizedError {
        let errorDescription: String?
    }

    func waitForPlan() async {
        await planning?.value
        await plan?.buffer.waitUntilFinished()
    }

    func stopPlan() {
        planning?.cancel()
        plan?.buffer.cancel()
    }

    func closePlan() {
        stopPlan()
        plan = nil
    }

    var showsOriginalPlan: Bool {
        get { plan?.showsOriginal ?? false }
        set { plan?.showsOriginal = newValue }
    }
}

extension CostlyStatement {
    /// A server counts the same text apart for each database, and PostgreSQL
    /// for each login.
    fileprivate func isSame(as other: CostlyStatement) -> Bool {
        key == other.key && database == other.database && login == other.login
    }
}
