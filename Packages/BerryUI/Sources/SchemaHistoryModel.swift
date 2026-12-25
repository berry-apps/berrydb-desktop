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
        var groups = SchemaChangeGroups()
        var isLoading = true
        var failure: String?
        /// The oldest record: what the first check found, which is not a
        /// change, so nothing of it is read or listed.
        var isFirstRecord = false
    }

    private(set) var marks: Marks = .loading
    private(set) var detail: Detail?
    var selectedID: Int64? {
        didSet { if selectedID != oldValue { loadDetail() } }
    }

    @ObservationIgnored private let readMarks: @MainActor () async throws -> [SchemaChangeRecord]
    @ObservationIgnored private let readEntries: @MainActor (Int64, String?) async throws -> Page
    /// The change to open at, until the marks that hold it have loaded.
    @ObservationIgnored private var startID: Int64?
    @ObservationIgnored private(set) var detailLoad: Task<Void, Never>?

    init(
        startID: Int64? = nil,
        marks: @escaping @MainActor () async throws -> [SchemaChangeRecord],
        entries: @escaping @MainActor (Int64, String?) async throws -> Page
    ) {
        self.startID = startID
        readMarks = marks
        readEntries = entries
    }

    /// Opens at `id` once it is among the marks; right away when it already
    /// is.
    func open(at id: Int64?) {
        guard let id else { return }
        startID = id
        if case let .loaded(loaded) = marks { select(in: loaded) }
    }

    /// Reads the marks again. The selection stays when its mark is still
    /// listed; otherwise the newest mark is selected.
    func loadMarks() async {
        do {
            let loaded = try await readMarks()
            guard !Task.isCancelled else { return }
            marks = .loaded(loaded)
            select(in: loaded)
        } catch {
            guard !Task.isCancelled else { return }
            marks = .failed(error.localizedDescription)
        }
    }

    private func select(in loaded: [SchemaChangeRecord]) {
        let ids = loaded.compactMap(\.id)
        if let startID, ids.contains(startID) {
            self.startID = nil
            selectedID = startID
        } else if selectedID.map(ids.contains) != true {
            selectedID = ids.first
        }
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
        if case let .loaded(loaded) = marks, let oldest = loaded.last, oldest.id == markID, oldest.addsOnly {
            detail = Detail(markID: markID, isLoading: false, isFirstRecord: true)
            detailLoad = nil
            return
        }
        detail = Detail(markID: markID)
        detailLoad = Task { [weak self, readEntries] in
            var cursor: String?
            do {
                repeat {
                    let page = try await readEntries(markID, cursor)
                    guard !Task.isCancelled, let self, self.detail?.markID == markID else { return }
                    cursor = page.next
                    self.detail?.groups.append(page.entries)
                    self.detail?.isLoading = cursor != nil
                } while cursor != nil
            } catch {
                guard !Task.isCancelled, let self, self.detail?.markID == markID else { return }
                self.detail?.isLoading = false
                self.detail?.failure = error.localizedDescription
            }
        }
    }
}
