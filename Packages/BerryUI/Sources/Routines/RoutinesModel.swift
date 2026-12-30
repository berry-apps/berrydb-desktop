import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Observation

/// The routines on the screen, and what of them is shown. The window keeps it:
/// the view and its state are gone while another tab is in front.
///
/// Rows, the search among names and the question what uses a table are worked
/// out off the main actor, so that a list of thousands scrolls and filters
/// without a pause.
@MainActor
@Observable
final class RoutinesModel {
    /// What a list depends on.
    struct Key: Equatable {
        var sessionID: UUID?
        var revision: Int?
        /// What a routine uses can change without a new revision of the
        /// tables.
        var readings = 0
        /// Moves with each reading of a production database.
        var once = 0
        var texts = Texts.kept
    }

    enum State {
        /// What stands in the way is in the status of the stored schema.
        case notRead
        case reading
        case read(RoutineList)
        case failed
    }

    /// Whether the texts can be searched.
    enum Texts: Equatable {
        case kept
        /// Those of a reading of a production database, in memory alone.
        case production
        case notKept
    }

    enum Rewrite: Equatable {
        case idle, running, gaveWay, needsSpace(Int), failed
    }

    enum TextSearch { case idle, running, done, failed }

    typealias Progress = @Sendable (RoutineCatalog.Step) async -> Void

    /// What the screen asks for. The defaults have nothing.
    struct Work {
        /// Nil when no routines were read.
        var load: @MainActor () async throws -> RoutineCatalog? = { nil }
        /// Asks the server about each of these routines.
        var readRest: @MainActor ([RoutineID], @escaping Progress) async -> RoutineReadingOutcome = { _, _ in .notNeeded }
        var hits: @MainActor (String) -> AsyncThrowingStream<RoutineSearch.Hit, any Error>? = { _ in nil }
        var deletedContent: @MainActor () async throws -> BerryStore.DeletedContent? = { nil }
        /// See `BerryStore.rewriteFile`.
        var rewriteFile: @MainActor () async throws -> Bool = { false }
    }

    private struct Rest {
        let id: UUID
        let task: Task<RoutineReadingOutcome, Never>
        var step: RoutineCatalog.Step?
    }

    /// How long nobody types before the texts are searched.
    static let pause: Duration = .milliseconds(250)

    private(set) var state = State.notRead
    var filter = RoutineList.Filter.all { didSet { if filter != oldValue { arrange() } } }
    var order = RoutineList.Order.tablesWritten { didSet { if order != oldValue { arrange(searchesTexts: false) } } }
    var typed = "" { didSet { if typed != oldValue { arrange() } } }

    /// Those that pass the filter, with what is typed in their name.
    private(set) var shown: [RoutineList.Row] = []
    /// How many pass the filter.
    private(set) var passing = 0
    /// How many of these have a text that can be searched.
    private(set) var passingTexts = 0
    /// Whether `shown` is what the filter and the typed text ask for.
    private(set) var isArranged = false
    /// What uses the table of the filter.
    private(set) var use: RoutineList.TableUse?
    /// Those that pass the filter, with what is typed in their text.
    private(set) var hits: [RoutineSearch.Hit] = []
    private(set) var textSearch = TextSearch.idle
    private(set) var texts = Texts.kept

    private var rest: Rest?
    /// How the last reading of the details ended.
    private(set) var restOutcome: RoutineReadingOutcome?

    private(set) var deleted: BerryStore.DeletedContent?
    private(set) var rewrite = Rewrite.idle

    @ObservationIgnored private let work: Work
    /// What `state` was made for. Nil while another list is loaded, so that a
    /// load that is cancelled is made up for.
    @ObservationIgnored private var loaded: Key?
    /// The session of the list on the screen.
    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var loads = 0
    /// For a test to wait for.
    @ObservationIgnored private(set) var arranging: Task<Void, Never>?
    @ObservationIgnored private(set) var searching: Task<Void, Never>?
    /// The table that `use` is about.
    @ObservationIgnored private var usedTable: TableRef?
    /// Only the last arrangement that began counts.
    @ObservationIgnored private var turn = 0
    /// Whether the texts are still to be searched for what is typed.
    @ObservationIgnored private var owesTextSearch = false

    init(work: Work = Work()) { self.work = work }

    var list: RoutineList? { if case .read(let list) = state { list } else { nil } }
    var isReadingRest: Bool { rest != nil }
    var restStep: RoutineCatalog.Step? { rest?.step }
    /// What is typed, as it is searched for.
    var needle: String { typed.trimmingCharacters(in: .whitespaces) }

    /// What the assistant is told about the tab: numbers and no name, no text
    /// and nothing that was typed.
    var facts: [String] {
        guard let list else { return ["The list of functions, procedures and triggers. It is not read yet."] }
        return [
            "The list of functions, procedures and triggers of this connection. No name and no text of them is given here.",
            "In the list: \(list.count).", "Build statements while they run: \(list.building).", "Text not read: \(list.unread).",
        ]
    }

    // MARK: The list

    /// Loads the list when something was read since, or the last try failed.
    /// What was shown stays until then.
    func load(_ key: Key) async {
        guard key != loaded else { return }
        loads += 1
        let number = loads
        loaded = nil
        if list == nil || key.sessionID != sessionID { state = .reading }
        let found: State
        do {
            if let catalog = try await work.load() {
                found = .read(try await offMainActor { RoutineList(catalog) })
            } else {
                found = .notRead
            }
        } catch {
            guard number == loads, !Task.isCancelled else { return }
            found = .failed
        }
        var deleted: BerryStore.DeletedContent?
        if key.texts == .notKept { deleted = try? await work.deletedContent() }
        guard number == loads, !Task.isCancelled else { return }
        (state, self.deleted, texts, sessionID) = (found, deleted, key.texts, key.sessionID)
        if case .failed = found {} else { loaded = key }
        (use, usedTable) = (nil, nil)
        arrange()
    }

    /// Only the routines that use one table.
    func show(table: TableRef) {
        typed = ""
        filter = .using(table)
    }

    /// The texts are gone. A tab that is not in front loads nothing, and would
    /// keep parts of them.
    func forgetHits() {
        searching?.cancel()
        (hits, textSearch) = ([], .idle)
    }

    /// The tab closes, or the window shows another connection.
    func reset() {
        stop()
        loads += 1
        turn += 1
        arranging?.cancel()
        searching?.cancel()
        (state, loaded, sessionID, texts) = (.notRead, nil, nil, .kept)
        (filter, order, typed) = (.all, .tablesWritten, "")
        (shown, use, usedTable, hits, textSearch) = ([], nil, nil, [], .idle)
        (passing, passingTexts, isArranged) = (0, 0, false)
        (rest, restOutcome, deleted, rewrite) = (nil, nil, nil, .idle)
    }

    private func arrange(searchesTexts: Bool = true) {
        turn += 1
        isArranged = false
        arranging?.cancel()
        if searchesTexts {
            searching?.cancel()
            (hits, textSearch, owesTextSearch) = ([], .idle, true)
        }
        guard let list else {
            (shown, use, usedTable) = ([], nil, nil)
            return
        }
        let number = turn, filter = filter, order = order, typed = typed
        let table: TableRef? = if case .using(let table) = filter { table } else { nil }
        let known = table == usedTable ? use : nil
        arranging = Task { [weak self] in
            let found = try? await offMainActor {
                let use = known ?? table.map(list.use(of:))
                let rows = list.rows(filter, order, typed: typed, use: use)
                return (use: use, rows: rows)
            }
            guard let self, let found, number == self.turn else { return }
            (self.shown, self.use, self.usedTable) = (found.rows.named, found.use, table)
            (self.passing, self.passingTexts) = (found.rows.passing, found.rows.texts)
            self.isArranged = true
            if self.owesTextSearch { self.searchTexts(among: found.rows.ids) }
        }
    }

    // MARK: Texts

    /// - Parameter passing: nil for all.
    private func searchTexts(among passing: Set<RoutineID>?) {
        owesTextSearch = false
        let needle = needle
        guard !needle.isEmpty, texts != .notKept, let found = work.hits(needle) else { return }
        textSearch = .running
        searching = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.pause)
                // A word that all texts have is found thousands of times, and
                // the list is drawn for each change of `hits`.
                var part: [RoutineSearch.Hit] = [], isFirst = true
                var next = ContinuousClock.now
                for try await hit in found where passing?.contains(hit.id) != false {
                    part.append(hit)
                    guard isFirst || ContinuousClock.now >= next else { continue }
                    try Task.checkCancellation()
                    self?.hits += part
                    (part, isFirst) = ([], false)
                    next = ContinuousClock.now + .milliseconds(100)
                }
                try Task.checkCancellation()
                self?.hits += part
                self?.textSearch = .done
            } catch {
                if !Task.isCancelled { self?.textSearch = .failed }
            }
        }
    }

    // MARK: Readings

    /// Reads the details that are missing, until `stop()`. What was read by
    /// then is kept.
    func readRest() async {
        guard rest == nil, let routines = list?.withoutDetails, !routines.isEmpty else { return }
        let id = UUID()
        let task = Task { [work, weak self] in
            await work.readRest(routines) { [weak self] step in await self?.note(step, of: id) }
        }
        (rest, restOutcome) = (Rest(id: id, task: task), nil)
        let outcome = await task.value
        // The tab can have closed meanwhile, and show another connection.
        guard rest?.id == id else { return }
        (rest, restOutcome) = (nil, outcome)
    }

    private func note(_ step: RoutineCatalog.Step, of id: UUID) {
        if rest?.id == id { rest?.step = step }
    }

    func stop() { rest?.task.cancel() }

    // MARK: Deleted texts

    /// Removes what is left of deleted texts in the file of the store.
    func rewriteFile() async {
        guard rewrite != .running else { return }
        rewrite = .running
        do {
            rewrite = try await work.rewriteFile() ? .gaveWay : .idle
        } catch let error as BerryStore.NotEnoughSpace {
            rewrite = .needsSpace(error.neededBytes)
        } catch {
            rewrite = .failed
        }
        if let now = try? await work.deletedContent() { deleted = now }
    }
}
