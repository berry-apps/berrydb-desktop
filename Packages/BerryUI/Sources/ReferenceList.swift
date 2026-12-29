import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// What a search tells before it ends.
struct ReferenceNews: Sendable {
    /// The rows that have the typed key. They are the first of those that the
    /// search ends with.
    let keyFound: @Sendable (ReferencedTable.Page) async -> Void
    /// True when it waits for its turn on the server, and false after that.
    let waits: @Sendable (Bool) -> Void
}

/// How the rows are found that a cell of a foreign key can refer to.
@MainActor
struct ReferenceSource {
    /// The table as messages name it until it is found.
    let tableName: String
    /// Nil when the catalog does not say what the key refers to.
    let table: @MainActor () async throws -> ReferencedTable?
    let rows: @MainActor (
        ReferencedTable, _ text: String, _ current: [BerryValue], _ shown: [String], _ news: ReferenceNews
    ) async throws -> ReferencedTable.Page
    /// The columns the user chose to see; nil for the proposed ones.
    let chosenColumns: (ReferencedTable) -> [String]?
    let choose: (ReferencedTable, [String]) -> Void
    let hasOpenTransaction: () -> Bool
    /// That of the table with the key.
    var schema: String?
    /// How long a text has to stay before it is searched.
    var pause: Duration = .milliseconds(250)
    /// The list is gone, and with it the need for the connection that its
    /// searches opened.
    var onClose: () -> Void = {}
}

/// The rows that a cell of a foreign key can refer to, as far as they are
/// found.
@MainActor
@Observable
final class ReferenceList {
    @ObservationIgnored private let source: ReferenceSource
    @ObservationIgnored private let input: ColumnInput
    /// What the row has now in the columns with these names.
    @ObservationIgnored private let values: ([String]) -> [BerryValue]
    @ObservationIgnored private var loading: Task<ReferencedTable?, any Error>?
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private var text = ""
    /// Counts the searches, so that news of an earlier one is not taken.
    @ObservationIgnored private var round = 0
    /// Whether rows of the table were read, so that a refused search is one of
    /// the names alone.
    @ObservationIgnored private var hasRead = false

    private(set) var table: ReferencedTable?
    private(set) var page = ReferencedTable.Page()
    private(set) var shown: [String] = []
    private(set) var isSearching = false
    /// Whether the rows with the typed key are there. The names can still be
    /// searched then, and the rows stay when that fails.
    private(set) var hasKeyRows = false
    /// Whether the search waits for a reading on the same server.
    private(set) var isWaitingForTurn = false
    /// Why there are no rows, or none but those with the typed key.
    private(set) var problem: String?
    /// Called once for a search: when the rows with the typed key are there,
    /// or else when it has ended.
    @ObservationIgnored var onEnd: () -> Void = {}

    init(_ source: ReferenceSource, input: ColumnInput, values: @escaping ([String]) -> [BerryValue]) {
        self.source = source
        self.input = input
        self.values = values
    }

    /// Two foreign keys can share the column, so that only the table that was
    /// found is certain. One of another schema is named with it.
    var tableName: String {
        guard let found = table?.table else { return source.tableName }
        guard let own = source.schema, let schema = found.database, schema != own else { return found.name }
        return "\(schema).\(found.name)"
    }

    var note: String? { source.hasOpenTransaction() ? L("Rows added in the open transaction are not in this list.") : nil }

    // MARK: Search

    func find(_ text: String) {
        search?.cancel()
        self.text = text
        round += 1
        isSearching = true
        hasKeyRows = false
        isWaitingForTurn = false
        problem = nil
        search = Task {
            do {
                if !text.isEmpty { try await Task.sleep(for: source.pause) }
                let found = try await rows(matching: text)
                try Task.checkCancellation()
                end(found)
            } catch {
                guard !Task.isCancelled else { return }
                end(problem: message(for: error))
            }
        }
    }

    private func rows(matching text: String) async throws -> ReferencedTable.Page {
        // The next text needs the table as well, so that a cancelled search
        // does not cancel this.
        let loading = loading ?? Task { [source] in try await source.table() }
        self.loading = loading
        guard let table = try await loading.value else { throw UnknownReference() }
        try Task.checkCancellation()
        if self.table == nil {
            self.table = table
            shown = (source.chosenColumns(table) ?? table.proposed).filter(table.columns.contains)
        }
        return try await source.rows(table, text, values(table.keyColumns), shown, news(of: round))
    }

    private func news(of round: Int) -> ReferenceNews {
        ReferenceNews(
            keyFound: { @MainActor [weak self] page in self?.showKey(page, of: round) },
            waits: { [weak self] isWaiting in Task { @MainActor [weak self] in self?.wait(isWaiting, in: round) } }
        )
    }

    private func showKey(_ found: ReferencedTable.Page, of round: Int) {
        guard round == self.round, isSearching else { return }
        page = found
        hasKeyRows = true
        hasRead = true
        onEnd()
    }

    private func wait(_ isWaiting: Bool, in round: Int) {
        guard round == self.round, isSearching else { return }
        isWaitingForTurn = isWaiting
    }

    /// Without `found` the rows of an earlier text are taken away.
    private func end(_ found: ReferencedTable.Page? = nil, problem: String? = nil) {
        if let found {
            page = found
            hasRead = true
        } else if !hasKeyRows {
            page = ReferencedTable.Page()
        }
        self.problem = problem
        isSearching = false
        isWaitingForTurn = false
        if !hasKeyRows { onEnd() }
    }

    /// Ends a search that takes the user too long.
    func stop() {
        guard isSearching else { return }
        search?.cancel()
        end(problem: L("The search was stopped. A key can still be typed."))
    }

    func close() {
        onEnd = {}
        search?.cancel()
        loading?.cancel()
        source.onClose()
    }

    private struct UnknownReference: Error {}

    private func message(for error: any Error) -> String {
        switch error {
        case is SideReadTimedOut: L("The search in “\(tableName)” took too long and was stopped. A key can still be typed.")
        case let error as ValuesNotSendable:
            L("This connection uses the character set “\(error.characterSet)”, in which BerryDB cannot search for this text.")
        case is UnknownReference: L("The database does not say which columns of “\(tableName)” this key refers to. A key can still be typed.")
        case is SidePlanRefused where hasRead && !text.isEmpty:
            L("BerryDB got no further connection to search “\(tableName)” by name. A key can still be typed.")
        case is SidePlanRefused: L("“\(tableName)” can only be read in the session of this window, so it is not searched here. A key can still be typed.")
        default: L("“\(tableName)” could not be read, but a key can still be typed: \(error.localizedDescription)")
        }
    }

    // MARK: Columns

    func setShown(_ column: String, _ isShown: Bool) {
        guard let table else { return }
        let chosen = Set(shown.filter { $0 != column } + (isShown ? [column] : []))
        shown = table.columns.filter(chosen.contains)
        source.choose(table, shown)
        find(text)
    }

    // MARK: Lines

    func label(of row: ReferencedTable.Row) -> String {
        let key = row.key.map(Self.text).joined(separator: ", ")
        return ([key] + row.shown.filter { !$0.isNull }.map(Self.text)).joined(separator: " · ")
    }

    private static func text(_ value: BerryValue) -> String { RowValuePreview(value, limit: 80).shown }

    func cells(of row: ReferencedTable.Row) -> [String: BerryValue] {
        Dictionary(zip(table?.keyColumns ?? [], row.key)) { first, _ in first }
    }

    func isCurrent(_ row: ReferencedTable.Row) -> Bool {
        guard let table else { return false }
        return values(table.keyColumns).map(\.displayString) == row.key.map(\.displayString)
    }

    /// Whether the column can take the text as a key.
    func takes(_ text: String) -> Bool { !text.isEmpty && (try? input.entered(text)) != nil }

    /// Whether a text that the column takes is a key and not part of a name.
    func isKeyTyped(_ text: String) -> Bool { input.input != .text && takes(text) }

    /// Whether the key has no other columns, as far as that is known.
    var isSingle: Bool { table?.keyColumns.count == 1 }

    /// The row that has the typed key. Several rows can have the same value in
    /// one of the columns of a key; then the rest of the row decides.
    var exactRow: Int? {
        let exact = page.rows.prefix(page.exactCount)
        guard exact.count > 1, let table else { return exact.isEmpty ? nil : 0 }
        let current = values(table.keyColumns).map(\.displayString)
        return exact.firstIndex { row in
            current.indices.allSatisfy { $0 == table.searchedIndex || row.key[$0].displayString == current[$0] }
        }
    }
}
