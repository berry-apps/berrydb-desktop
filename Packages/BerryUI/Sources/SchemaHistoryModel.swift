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
        var groups = SchemaChangeGroups()
        var isLoading = true
        var failure: String?
        /// The oldest record: what the first check found, which is not a
        /// change, so nothing of it is read or listed.
        var isFirstRecord = false
        /// Where its changes came from; nil until they are all read.
        var origins: SchemaChangeOrigins.Reading?
        /// The origins of each table or view.
        var parts: [SchemaObjectKey: [SchemaChangeOrigins.Part]] = [:]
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
    private(set) var shown: (marks: [SchemaChangeRecord], object: SchemaObjectKey?, isRecorded: Bool) = ([], nil, true) { didSet { tell() } }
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
    /// Hears of everything that is shown, as values: held by the window, the
    /// model would hold the window in turn.
    @ObservationIgnored private let onShow: @MainActor (ToolScreens.SchemaHistory) -> Void
    /// The change to open at, until the marks that hold it have loaded.
    @ObservationIgnored private var startID: Int64?
    /// The table or view asked for, or nil for all. `shown` follows once its
    /// marks are read.
    @ObservationIgnored private var object: SchemaObjectKey?
    @ObservationIgnored private(set) var marksLoad: Task<Void, Never>?
    @ObservationIgnored private(set) var detailLoad: Task<Void, Never>?

    init(
        startID: Int64? = nil, object: SchemaObjectKey? = nil, marks: @escaping ReadMarks, entries: @escaping ReadEntries,
        recorded: @escaping ReadRecorded = { [] }, origins: @escaping ReadOrigins = { _, _ in nil },
        onShow: @escaping @MainActor (ToolScreens.SchemaHistory) -> Void = { _ in }
    ) {
        self.startID = startID
        self.object = object
        readMarks = marks
        readEntries = entries
        readRecorded = recorded
        readOrigins = origins
        self.onShow = onShow
    }

    private func tell() {
        onShow(ToolScreens.SchemaHistory(marks: marks, shown: shown.marks, object: shown.object, detail: detail))
    }

    /// Opens at `id` once it is among the marks; right away when it already
    /// is.
    func open(at id: Int64?) {
        guard let id else { return }
        startID = id
        if case .loaded = marks { select() }
    }

    /// Shows the changes of one table or view, or of all. What was shown
    /// before stays until they are read.
    func show(only object: SchemaObjectKey?) {
        guard object != self.object else { return }
        self.object = object
        marksLoad = Task { await loadMarks() }
    }

    /// Reads the marks again. The selection stays when its mark is still
    /// listed; otherwise the newest mark is selected. A pass adds the rules
    /// that changed to its mark last, which moves the end of the mark, so one
    /// that ended later than before is read again.
    func loadMarks() async {
        let object = self.object
        do {
            let known = self.shown.marks.first { $0.id == selectedID }
            let loaded = try await readMarks(nil)
            var shown = loaded
            var isRecorded = true
            if let object {
                let first = Self.firstRecord(in: loaded)
                let touching = try await readMarks(object)
                shown = touching.filter { $0.id != first }
                if touching.isEmpty { isRecorded = try await readRecorded().contains(object) }
            }
            guard !Task.isCancelled, object == self.object else { return }
            marks = .loaded(loaded)
            self.shown = (shown, object, isRecorded)
            select()
            let now = shown.first { $0.id == selectedID }
            let hasMore = known != nil && now?.finishedAt != known?.finishedAt
            if let detail, detail.object != object || hasMore { loadDetail() }
        } catch {
            guard !Task.isCancelled, object == self.object else { return }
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
        guard case let .loaded(marks) = marks, let detail, !detail.isLoading, !detail.isFirstRecord,
              let place = marks.firstIndex(where: { $0.id == detail.markID }) else { return }
        let earlier = marks.dropFirst(place + 1).first
        let origins = await readOrigins(marks[place], earlier)
        let groups = detail.groups.groups
        // Each row is compared with each statement of the period.
        let parts = await Task.detached(priority: .userInitiated) { () -> [SchemaObjectKey: [SchemaChangeOrigins.Part]] in
            guard case .known(let known)? = origins else { return [:] }
            return Dictionary(groups.map { ($0.id, known.parts(of: $0)) }, uniquingKeysWith: { first, _ in first })
        }.value
        guard self.detail?.markID == detail.markID, self.detail?.object == detail.object else { return }
        self.detail?.origins = origins
        self.detail?.parts = parts
    }

    /// Reads the selected change from its start. A mark's entries do not move
    /// once it is listed, so only a new selection, or a retry after a failed
    /// read, reads them.
    func loadDetail() {
        detailLoad?.cancel()
        guard let markID = selectedID else {
            detail = nil
            detailLoad = nil
            return
        }
        if case let .loaded(loaded) = marks, Self.firstRecord(in: loaded) == markID {
            detail = Detail(markID: markID, object: object, isLoading: false, isFirstRecord: true)
            detailLoad = nil
            return
        }
        detail = Detail(markID: markID, object: object)
        detailLoad = Task { [weak self, readEntries, object] in
            var cursor: String?
            do {
                repeat {
                    let page = try await readEntries(markID, object, cursor)
                    guard !Task.isCancelled, let self, self.detail?.markID == markID else { return }
                    cursor = page.next
                    self.detail?.groups.append(page.entries)
                    self.detail?.isLoading = cursor != nil
                } while cursor != nil
                await self?.loadOrigins()
            } catch {
                guard !Task.isCancelled, let self, self.detail?.markID == markID else { return }
                self.detail?.isLoading = false
                self.detail?.failure = error.localizedDescription
            }
        }
    }
}
