import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Observation

/// What the schema history shows: the recorded changes, the selected one and
/// what it did. A change is read a page at a time, and each page is shown as
/// it arrives, so a change with thousands of entries shows its first ones
/// while the rest is still being read.
@MainActor
@Observable
final class SchemaHistoryModel {
    typealias Page = (entries: [GraphReader.ChangeEntry], next: String?)

    enum Marks {
        case loading
        case failed(String)
        /// Newest first.
        case loaded([SchemaChangeRecord])
    }

    /// What the selected change did, as far as it has been read.
    struct Detail {
        let markID: Int64
        /// The table or view it was read for, or nil for all of the change.
        let object: SchemaObjectKey?
        /// The function, procedure or trigger it was read for.
        var routine: RoutineID?
        var groups = SchemaChangeGroups()
        /// What happened to functions, procedures and triggers, read after the
        /// tables and views.
        var routines: [RoutineChangeRow] = []
        /// What stands above them.
        var routineNotes: [String] = []
        var isLoading = true
        var failure: String?
        /// The oldest record: what the first check found, which is not a
        /// change, so none of its tables and views is read or listed.
        var isFirstRecord = false
        /// Where its changes came from; nil until they are all read.
        var origins: SchemaChangeOrigins.Reading?
        /// The origins of each table or view.
        var parts: [SchemaObjectKey: [SchemaChangeOrigins.Part]] = [:]

        /// Whether `mark` counts routines that are not listed any more: a
        /// version is deleted some time after another one took its place. Not
        /// where nothing at all is left, which is said in its own words.
        func lacksRoutines(of mark: SchemaChangeRecord) -> Bool {
            guard !isLoading, failure == nil, object == nil, routine == nil else { return false }
            return routines.count < mark.routineCount && (!groups.isEmpty || !routines.isEmpty || isFirstRecord)
        }

        /// Whether there is something to say about its routines, below its tables
        /// and views.
        func hasRoutines(of mark: SchemaChangeRecord) -> Bool { !routines.isEmpty || lacksRoutines(of: mark) }

        /// Whether tables and views stand above its routines, so that a line at
        /// the top leads there. It is there before the routines are read, since
        /// one that came later would move what is being read.
        func leadsToRoutines(of mark: SchemaChangeRecord) -> Bool {
            object == nil && routine == nil && !groups.isEmpty && mark.routineCount > 0
        }
    }

    private(set) var marks: Marks = .loading { didSet { tell() } }
    /// Nil while they are read for the first time, false when that failed.
    var isLoaded: Bool? {
        switch marks {
        case .loading: nil
        case .failed: false
        case .loaded: true
        }
    }
    /// The marks to choose from, newest first. Of one `object`, those that
    /// touched it, with the counts of what they did to it. Not the first
    /// record: what the first check found is not a change. `isRecorded` tells
    /// an object that did not change from one that is not in the history.
    private(set) var shown: (marks: [SchemaChangeRecord], object: SchemaObjectKey?, routine: RoutineID?, isRecorded: Bool)
        = ([], nil, nil, true) { didSet { tell() } }
    private(set) var detail: Detail? { didSet { tell() } }
    var selectedID: Int64? {
        didSet { if selectedID != oldValue { loadDetail() } }
    }

    typealias ReadMarks = @MainActor (_ of: SchemaObjectKey?) async throws -> [SchemaChangeRecord]
    typealias ReadEntries = @MainActor (_ changeID: Int64, _ only: SchemaObjectKey?, _ cursor: String?) async throws -> Page
    @ObservationIgnored private let readMarks: ReadMarks
    @ObservationIgnored private let readEntries: ReadEntries
    typealias ReadOrigins = @MainActor (_ mark: SchemaChangeRecord, _ earlier: SchemaChangeRecord?) async -> SchemaChangeOrigins.Reading?
    @ObservationIgnored private let readOrigins: ReadOrigins
    typealias ReadRecorded = @MainActor () async throws -> [SchemaObjectKey]
    @ObservationIgnored private let readRecorded: ReadRecorded
    @ObservationIgnored private let routines: RoutineHistory
    /// As the window has it now. The texts that were compared go when it
    /// changes: turning them off deletes them from the store.
    @ObservationIgnored var setting: RoutineHistory.Setting {
        didSet { if setting != oldValue { loadDetail() } }
    }
    /// Why a change of the text of the routine that is shown is not recorded.
    private(set) var unrecordedText: RoutineGap?
    /// Texts of the selected change that were compared, so that a card that is
    /// scrolled back has its height at once. When there are more than a person
    /// scrolls back to, those go that were asked for the longest ago. `round`
    /// moves when all are read anew.
    private(set) var texts: (known: [RoutineChangeRow.ID: RoutineTextChange], round: Int) = ([:], 0)
    /// The rows of `texts.known`, the one asked for last at the end. A card asks
    /// each time it appears, so those on the screen stand there. No card is drawn
    /// anew when this moves.
    @ObservationIgnored private var asked: [RoutineChangeRow.ID] = []
    static let keptTexts = 300
    /// Hears of everything that is shown, as values: held by the window, the
    /// model would hold the window in turn.
    @ObservationIgnored private let onShow: @MainActor (ToolScreens.SchemaHistory) -> Void
    /// The change to open at, until the marks that hold it have loaded.
    @ObservationIgnored private var startID: Int64?
    /// The table or view asked for, or nil for all. `shown` follows once its
    /// marks are read.
    @ObservationIgnored private var object: SchemaObjectKey?
    /// The same for a function, procedure or trigger. One of the two is nil.
    @ObservationIgnored private var routine: RoutineID?
    @ObservationIgnored private(set) var marksLoad: Task<Void, Never>?
    @ObservationIgnored private(set) var detailLoad: Task<Void, Never>?

    init(
        startID: Int64? = nil, object: SchemaObjectKey? = nil, marks: @escaping ReadMarks, entries: @escaping ReadEntries,
        recorded: @escaping ReadRecorded = { [] }, origins: @escaping ReadOrigins = { _, _ in nil },
        routine: RoutineID? = nil, routines: RoutineHistory = RoutineHistory(),
        onShow: @escaping @MainActor (ToolScreens.SchemaHistory) -> Void = { _ in }
    ) {
        self.startID = startID
        self.object = object
        self.routine = object == nil ? routine : nil
        self.routines = routines
        setting = routines.setting
        readMarks = marks
        readEntries = entries
        readRecorded = recorded
        readOrigins = origins
        self.onShow = onShow
    }

    private func tell() {
        onShow(ToolScreens.SchemaHistory(
            marks: marks, shown: shown.marks, object: shown.object, isOfOneRoutine: shown.routine != nil, detail: detail
        ))
    }

    /// Opens at `id` once it is among the marks; right away when it already
    /// is.
    func open(at id: Int64?) {
        guard let id else { return }
        startID = id
        if case .loaded = marks { select() }
    }

    /// Shows the changes of one table or view, of one function, procedure or
    /// trigger, or of all. What was shown before stays until they are read.
    func show(only object: SchemaObjectKey?, routine: RoutineID? = nil) {
        guard object != self.object || routine != self.routine else { return }
        self.object = object
        self.routine = routine
        marksLoad = Task { await loadMarks() }
    }

    /// Reads the marks again. The selection stays when its mark is still
    /// listed; otherwise the newest mark is selected. A pass adds the rules
    /// that changed to its mark last, which moves the end of the mark, so one
    /// that ended later than before is read again. The routines are read after
    /// that and move its count.
    func loadMarks() async {
        let object = self.object, routine = self.routine
        do {
            let known = self.shown.marks.first { $0.id == selectedID }
            let loaded = try await readMarks(nil)
            var shown = loaded
            var isRecorded = true, unrecordedText: RoutineGap?
            if let object {
                let first = Self.firstRecord(in: loaded)
                let touching = try await readMarks(object)
                shown = touching.filter { $0.id != first }
                if touching.isEmpty { isRecorded = try await readRecorded().contains(object) }
            } else if let routine {
                // The first list of routines is no change, so what stands in
                // the first record happened after it.
                shown = try await routines.marks(routine)
                unrecordedText = try await routines.gap(routine)
                if shown.isEmpty { isRecorded = try await routines.recorded().contains(routine) }
            }
            guard !Task.isCancelled, object == self.object, routine == self.routine else { return }
            marks = .loaded(loaded)
            self.unrecordedText = unrecordedText
            self.shown = (shown, object, routine, isRecorded)
            select()
            let now = shown.first { $0.id == selectedID }
            let hasMore = known != nil && (now?.finishedAt != known?.finishedAt || now?.routineCount != known?.routineCount)
            if let detail, detail.object != object || detail.routine != routine || hasMore { loadDetail() }
        } catch {
            guard !Task.isCancelled, object == self.object, routine == self.routine else { return }
            marks = .failed(error.localizedDescription)
        }
    }

    /// The mark of what the first check found, told by its place among all
    /// marks: the oldest one, unless it did more than add.
    static func firstRecord(in marks: [SchemaChangeRecord]) -> Int64? { marks.last.flatMap { $0.addsOnly ? $0.id : nil } }

    private func select() {
        let ids = shown.marks.compactMap(\.id)
        if let startID, ids.contains(startID) {
            self.startID = nil
            selectedID = startID
        } else if selectedID.map(ids.contains) != true {
            selectedID = ids.first
        }
    }

    /// Looks up again which statements made the selected change, once all of
    /// it is read.
    func loadOrigins() async {
        // Routines of a change are not looked up among the statements.
        guard case let .loaded(marks) = marks, let detail, !detail.isLoading, !detail.isFirstRecord,
              detail.routines.isEmpty || !detail.groups.isEmpty,
              let place = marks.firstIndex(where: { $0.id == detail.markID }) else { return }
        let earlier = marks.dropFirst(place + 1).first
        let origins = await readOrigins(marks[place], earlier)
        let groups = detail.groups.groups
        // Each row is compared with each statement of the period.
        let parts = await Task.detached(priority: .userInitiated) { () -> [SchemaObjectKey: [SchemaChangeOrigins.Part]] in
            guard case .known(let known)? = origins else { return [:] }
            return Dictionary(groups.map { ($0.id, known.parts(of: $0)) }, uniquingKeysWith: { first, _ in first })
        }.value
        guard self.detail?.markID == detail.markID, self.detail?.object == detail.object, self.detail?.routine == detail.routine else { return }
        self.detail?.origins = origins
        self.detail?.parts = parts
    }

    /// Reads the selected change from its start. A mark's entries do not move
    /// once it is listed, so only a new selection, or a retry after a failed
    /// read, reads them.
    func loadDetail() {
        detailLoad?.cancel()
        texts = ([:], texts.round + 1)
        asked = []
        guard let markID = selectedID else {
            detail = nil
            detailLoad = nil
            return
        }
        var isFirst = false
        if case let .loaded(loaded) = marks { isFirst = routine == nil && Self.firstRecord(in: loaded) == markID }
        let mark = shown.marks.first { $0.id == markID }
        let hasRoutines = routine != nil || object == nil && (mark?.routineCount ?? 0) > 0
        detail = Detail(markID: markID, object: object, routine: routine, isLoading: !isFirst || hasRoutines, isFirstRecord: isFirst)
        guard !isFirst || hasRoutines else {
            detailLoad = nil
            return
        }
        let hasTables = !isFirst && routine == nil
        detailLoad = Task { [weak self, readEntries, routines, object, routine, setting] in
            var cursor: String?
            do {
                if hasTables {
                    repeat {
                        let page = try await readEntries(markID, object, cursor)
                        guard !Task.isCancelled, let self, self.detail?.markID == markID else { return }
                        cursor = page.next
                        self.detail?.groups.append(page.entries)
                        self.detail?.isLoading = cursor != nil || hasRoutines
                    } while cursor != nil
                }
                if hasRoutines {
                    let rows = try await routines.rows(markID, routine)
                    guard !Task.isCancelled, let self, self.detail?.markID == markID else { return }
                    self.detail?.routines = rows
                    self.detail?.routineNotes = RoutineHistoryText.notes(
                        on: rows, gaps: mark.map(RoutineReader.listGaps) ?? [], at: mark?.at, setting
                    )
                    self.detail?.isLoading = false
                }
                await self?.loadOrigins()
            } catch {
                guard !Task.isCancelled, let self, self.detail?.markID == markID else { return }
                self.detail?.isLoading = false
                self.detail?.failure = error.localizedDescription
            }
        }
    }

    // MARK: Texts of routines

    func knownText(of row: RoutineChangeRow) -> RoutineTextChange? { texts.known[row.id] }

    /// Reads and compares the texts of one routine that changed.
    func text(of row: RoutineChangeRow) async throws -> RoutineTextChange {
        if let known = texts.known[row.id] {
            if asked.last != row.id {
                asked.removeAll { $0 == row.id }
                asked.append(row.id)
            }
            return known
        }
        let round = texts.round, text = try await routines.text(row)
        // Another change can be selected by now, or the texts be deleted.
        guard round == texts.round, detail?.routines.contains(where: { $0.id == row.id }) == true, texts.known[row.id] == nil else { return text }
        // Each card on the screen hears of it, so once is enough.
        var texts = self.texts
        texts.known[row.id] = text
        asked.append(row.id)
        if asked.count > Self.keptTexts { texts.known[asked.removeFirst()] = nil }
        self.texts = texts
        return text
    }

    /// The same for a card, which finds the text in `knownText(of:)`. Returns
    /// why there is none. A card that is gone stops the reading, which is no
    /// failure: it starts anew when it is scrolled back.
    func readText(of row: RoutineChangeRow) async -> (any Error)? {
        do {
            _ = try await text(of: row)
            return nil
        } catch {
            return Task.isCancelled ? nil : error
        }
    }
}
