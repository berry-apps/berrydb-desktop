import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// One reading of a table as a person sees it: what it would take, how far it
/// is, and what it found. It begins with a click and never by itself.
///
/// The values of rows (`ReadingResult.values`) stay in `result`. Only numbers
/// go to the store of the app.
@MainActor
@Observable
public final class ReadingModel {
    /// What the model asks of the workspace.
    struct Work {
        var driver: DriverID
        /// Names the connection and the database, for the question.
        var place = ""
        var isProduction: @MainActor () -> Bool = { false }
        var isTransactionOpen: @MainActor () -> Bool = { false }
        var cost: @MainActor () async throws -> ReadingCost
        /// Reads at once, whether or not anybody takes the results, and the
        /// last one has an `end`, also after `pause`.
        var run: @MainActor (ReadingWay, ReadingLimits, ReadingMark?) -> AsyncStream<ReadingResult>
        var pause: @Sendable () async -> Void = {}
        /// Closes the connection that `cost` opened.
        var closeConnection: @Sendable () async -> Void = {}
        /// Of the table as it is now. Nil when they could not be read.
        var columns: @MainActor () async -> [ColumnInfo]? = { nil }
        /// Whether the numbers are in the store then. Nil where there is no
        /// place for them, as without a saved connection.
        var keep: (@MainActor (ReadingResult, [ColumnInfo]) async -> Bool)?
        /// The question before a reading of production.
        var ask: @MainActor (ReadingQuestion) async -> Bool = { _ in false }
        /// Lists the reading among the work that a step which ends it asks
        /// about, until the closure returns.
        var list: @MainActor (UnsavedWork.Item, _ untilOver: @escaping @MainActor () async -> Void) -> RunningWorkList.Work? = { _, _ in nil }
        var say: @MainActor (String) -> Void = { _ in }
        /// Puts the statement of a count into a query tab, without running it.
        var openStatement: (@MainActor () -> Void)?
        /// No other connection will ever see the database, as in memory.
        var isPrivate = false
    }

    public let reading: TableReading
    /// Nil until it is known, and `problem` says why it is not.
    public private(set) var cost: ReadingCost?
    /// The newest one. While `isRunning` its numbers still grow.
    public private(set) var result: ReadingResult?
    /// One of the offers of `cost`. Nil when a person has to choose: nothing is
    /// read until then.
    public var way: ReadingWay? {
        didSet {
            guard way != oldValue, let way else { return }
            limits = .usual(for: way, driver: work.driver, isProduction: isProduction)
        }
    }
    /// Where the reading ends although the table has more rows.
    var limits: ReadingLimits
    public private(set) var isRunning = false
    /// It was told to end, and its last result is on the way.
    private(set) var isEnding = false
    private(set) var isLoading = false
    private(set) var problem: String?
    /// Whether the numbers of the reading that has ended are in the store of
    /// the app. Nil without a number, and until it is known.
    private(set) var isKept: Bool?
    /// There is no connection to read on, so only a query tab can.
    private var hasNoConnection = false

    /// What came out, with the columns that the table had, and whether the
    /// numbers are in the store.
    @ObservationIgnored var onEnd: @MainActor (ReadingResult, [ColumnInfo]?, _ isKept: Bool) -> Void = { _, _, _ in }
    /// Whether a reading may begin or go on now. A screen can say no, also
    /// while a question is open: it is asked again after the answer. A reading
    /// that runs is not ended by it, and its result stays.
    ///
    /// It has to read observable state. The panel asks it while it is drawn and
    /// does not observe the closure, so its buttons follow only what is read.
    @ObservationIgnored public var mayBegin: @MainActor () -> Bool = { true }
    @ObservationIgnored let work: Work
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var asking: Task<Void, Never>?
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var columns: [ColumnInfo]?
    /// The columns could not be read for the reading that goes on.
    @ObservationIgnored private var lacksColumns = false
    @ObservationIgnored private var listed: RunningWorkList.Work?
    /// A person has agreed to this reading of production.
    @ObservationIgnored private var isApproved = false
    /// Tenths of the table that VoiceOver has said.
    @ObservationIgnored private var saidTenths = 0
    /// The rows that it has said, where there are no tenths.
    @ObservationIgnored private var saidRows: Int64 = 0
    /// Ended by `stop()`, so there is no going on.
    private var isStopped = false
    @ObservationIgnored private var isClosed = false

    public convenience init(_ reading: TableReading, in workspace: WorkspaceViewModel) {
        self.init(reading, work: workspace.readingWork(for: reading))
    }

    init(_ reading: TableReading, work: Work) {
        self.reading = reading
        self.work = work
        limits = .usual(for: .parts, driver: work.driver, isProduction: work.isProduction())
    }

    /// Whether only the number of rows is asked for, which a sample does not
    /// tell.
    var countsOnly: Bool { reading.measures.allSatisfy { $0 == .rows } }
    var isProduction: Bool { work.isProduction() }
    var isTransactionOpen: Bool { work.isTransactionOpen() }

    /// The ways that answer what is asked, the cheapest first.
    var offers: [ReadingCost.Offer] {
        (cost?.offers ?? []).filter { !(countsOnly && $0.way.isSample) }
    }

    private var chosen: ReadingCost.Offer? { offers.first { $0.way == way } }

    /// Whether a way can be chosen: before the reading, and after one that
    /// found that the table cannot be read in parts.
    var isChoosing: Bool {
        guard !isRunning, cost != nil else { return false }
        if case .notInParts? = result?.end { return true }
        return result == nil
    }

    public var canStart: Bool { isChoosing && chosen != nil && !isClosed && mayBegin() }
    /// The reading ended before the table did, and can go on from there.
    public var canGoOn: Bool { isPaused && mayBegin() }
    /// The place to go on from is there, also while no reading may begin.
    var isPaused: Bool { !isRunning && !isStopped && !isClosed && result?.mark != nil }
    /// Only a reading in parts has places to go on from.
    public var canPause: Bool { canStop && way == .parts }
    /// Not once its last result is there, while the columns are still read: a
    /// stop would then take the place to go on from.
    var canStop: Bool { isRunning && !isEnding && result?.end == nil }

    /// Whether the table seems to have more rows than the limits let a reading
    /// in parts come to.
    var endsBeforeTheTable: Bool {
        guard let most = limits.mostRows, let rows = cost?.tableRows else { return false }
        return rows - (result?.rowsRead ?? 0) > most
    }

    var canTryAgain: Bool { problem != nil && !(hasNoConnection && work.isPrivate) }
    /// Nil where a query tab does not help.
    var openStatement: (@MainActor () -> Void)? { hasNoConnection && countsOnly ? work.openStatement : nil }

    /// How much was read, rounded down. Nil when the estimate is not known or
    /// was too low: more rows than that were read.
    var percent: Int? {
        // One statement says nothing before its end.
        guard !(isRunning && way == .whole), let result, let rows = chosen?.rows ?? cost?.tableRows, rows > 0, result.rowsRead <= rows
        else { return nil }
        let percent = Int(Double(result.rowsRead) * 100 / Double(rows))
        // 100 says that nothing is left, which only the end can.
        return isRunning ? min(percent, 99) : percent
    }

    // MARK: What it takes

    /// Reads the catalog, and no row. Does nothing when it is known already.
    public func load() {
        guard cost == nil, !isLoading, !isClosed else { return }
        (isLoading, problem, hasNoConnection) = (true, nil, false)
        loading = Task {
            do {
                let found = try await work.cost()
                guard !Task.isCancelled else { return }
                show(found)
            } catch {
                guard !Task.isCancelled else { return }
                problem = ReadingText.problem(error)
                hasNoConnection = error as? SidePlanRefused == .noConnection
            }
            isLoading = false
        }
    }

    private func show(_ found: ReadingCost) {
        cost = found
        // A way that is new here gets the limits that go with it.
        way = nil
        // The mark of production can be newer than the session.
        let wanted = isProduction ? found.offers.first { $0.way.isSample }?.way : found.usual
        way = offers.contains { $0.way == wanted } ? wanted : nil
        // Nothing is left to choose, and nothing is read before a click.
        if offers.count == 1 { way = offers[0].way }
    }

    /// Forgets what was found, and asks anew what a reading takes. What was
    /// found stays while no other reading may begin.
    func startOver() {
        guard !isRunning, mayBegin() else { return }
        (cost, result, isKept, isStopped) = (nil, nil, nil, false)
        load()
    }

    // MARK: Reading

    /// Reads as `way` says, after a question in production.
    public func start() {
        guard canStart, asking == nil, let way else { return }
        isApproved = false
        begin(way, from: nil)
    }

    /// Goes on from where the reading ended.
    public func goOn() {
        guard canGoOn, asking == nil, let mark = result?.mark else { return }
        // The connection is another one now.
        if case .early(.connectionLost)? = result?.end { isApproved = false }
        begin(.parts, from: mark)
    }

    private func begin(_ way: ReadingWay, from mark: ReadingMark?) {
        guard !isApproved, isProduction || cost?.asksFirst == true else { return run(way, from: mark) }
        let question = ReadingQuestion(
            table: reading.table.name, place: work.place, isProduction: isProduction, title: ReadingText.title(reading),
            action: ReadingText.action(reading), cost: cost, way: way, limits: allowedLimits
        )
        asking = Task {
            let agrees = await work.ask(question)
            asking = nil
            guard agrees, !isClosed, mayBegin() else { return }
            // Only now: a yes to a reading that did not begin is not one to a
            // later reading.
            isApproved = true
            run(way, from: mark)
        }
    }

    /// The connection can have been marked as production since the limits were
    /// chosen.
    private var allowedLimits: ReadingLimits {
        var limits = limits
        if isProduction { limits.rests = true }
        return limits
    }

    private func run(_ way: ReadingWay, from mark: ReadingMark?) {
        (isRunning, isEnding, isStopped, saidTenths, saidRows) = (true, false, false, 0, 0)
        (isKept, lacksColumns) = (nil, false)
        if mark == nil { (result, columns) = (nil, nil) }
        let results = work.run(way, allowedLimits, mark)
        // Beside the reading, which does not wait for them.
        let asked = columns == nil ? Task { await readColumns() } : nil
        let running = Task {
            for await result in results { take(result) }
            if let asked { columns = await asked.value }
            await finish()
        }
        self.running = running
        listed = work.list(unsavedItem) { await running.value }
    }

    private func readColumns() async -> [ColumnInfo]? {
        let found = await work.columns()
        lacksColumns = found == nil
        listed?.item = unsavedItem
        return found
    }

    /// How the question before a step that ends the reading names it. The
    /// numbers so far stay when there are some and nothing is known that keeps
    /// them out of the store. One statement has none before its end.
    var unsavedItem: UnsavedWork.Item {
        let keepsNumbers = work.keep != nil && !lacksColumns && result.map { canBeKept($0) } == true
        return .runningReading(of: reading.table.name, keepsNumbers: keepsNumbers)
    }

    /// Not the rows of a sample for a count alone: they say nothing about the
    /// table, and would take the place of an "at least" in the store.
    private func canBeKept(_ result: ReadingResult) -> Bool {
        result.numbers.contains { $0.value != nil && !(countsOnly && $0.evidence.count == .sample) }
    }

    private func take(_ result: ReadingResult) {
        self.result = result
        listed?.item = unsavedItem
        guard result.end == nil else { return }
        if let percent {
            guard percent / 10 > saidTenths else { return }
            saidTenths = percent / 10
            work.say(ReadingText.progress(percent: saidTenths * 10))
        } else if result.rowsRead > 0, result.rowsRead / 10 >= saidRows {
            // Ten times as many as the last time.
            saidRows = result.rowsRead
            work.say(ReadingText.progress(rows: saidRows))
        }
    }

    private func finish() async {
        (isRunning, isEnding, listed) = (false, false, nil)
        guard let result, let end = result.end else { return }
        if case .notInParts(let left) = end { show(left) }
        work.say(ReadingText.spokenEnd(of: result, for: reading, isPaused: isPaused))
        // Without the columns nobody could tell later whether they changed.
        let isStored = if let columns, let keep = work.keep, canBeKept(result) { await keep(result, columns) } else { false }
        if result.numbers.contains(where: { $0.value != nil }) { isKept = isStored }
        onEnd(result, columns, isStored)
    }

    /// Ends at the last part that was read to its end.
    public func pause() {
        guard canPause else { return }
        end()
    }

    /// Ends the reading for good. What was read until then stays.
    public func stop() {
        guard canStop else { return }
        isStopped = true
        end()
    }

    private func end() {
        isEnding = true
        Task { [work] in await work.pause() }
    }

    /// Ends all that goes on, for a screen that is closed.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        loading?.cancel()
        isLoading = false
        guard !isRunning else { return stop() }
        Task { [work, loading] in
            await loading?.value
            await work.closeConnection()
        }
    }

    /// Until nothing goes on, for a test.
    func settle() async {
        await loading?.value
        await asking?.value
        await running?.value
    }
}

extension ReadingWay {
    var isSample: Bool { if case .sample = self { true } else { false } }
}
