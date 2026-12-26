import BerryCore
import BerryStore
import SwiftUI

/// The statements that Clear All deletes, and how it asks for that.
struct HistoryClearing: Equatable {
    var scope = HistoryScope.all
    var database: HistoryDatabase?

    var question: String {
        if let database { return L("Delete the history of the database “\(database.name)”?") }
        return scope == .all ? L("Delete the history of every connection?") : L("Delete the whole history of this connection?")
    }

    func detail(isSearching: Bool) -> String {
        let unknown = database.map {
            $0.includesUnknown
                ? L("Statements whose database is not recorded are deleted too.")
                : L("Statements whose database is not recorded are kept.")
        }
        let search = isSearching ? L("This includes statements that the search does not show.") : nil
        return [unknown, search, L("This cannot be undone.")].compactMap(\.self).joined(separator: " ")
    }
}

/// Query history viewer: searchable, paged list of executed statements
/// for the active profile, with one-click insert into a new query tab. Search
/// and paging happen in SQLite (`WorkspaceViewModel.refreshHistory`/
/// `loadMoreHistory`), so a large history stays flat in RAM and search hits the
/// whole table, not just a loaded slice.
struct HistoryView: View {
    let entries: [QueryHistoryEntry]
    let hasMore: Bool
    /// Called with the current search term to (re)load the first page.
    let onSearch: (String) -> Void
    /// Called as the list scrolls to its end to append the next page.
    let onLoadMore: () -> Void
    let onInsert: (String) -> Void
    let onClear: () -> Void
    /// The entry another screen opened the history at.
    var focus: UUID?
    var onShowNewest: () -> Void = {}
    /// Opens the recorded schema change that a statement made. False when
    /// there is none; nil where no schema is recorded.
    var onShowChange: ((QueryHistoryEntry) async -> Bool)?
    /// The database on screen, whose statements are shown unless `showsAll`.
    /// Nil where the server has one, or none is open.
    var database: String?
    /// Whether statements that do not say where they ran are among them.
    var listsUnknown = true
    var showsAll: Binding<Bool> = .constant(true)
    var clearing = HistoryClearing()
    /// Clear All would keep every statement that is listed.
    var clearsNothing = false
    let onClose: () -> Void

    @State private var search = ""
    @State private var withoutChange: UUID?
    @State private var asksToClear = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "clock.arrow.circlepath").accessibilityHidden(true)
                Text(L("History")).font(.headline)
                Spacer()
                // At one entry, those around it are shown wherever they ran.
                if let database, focus == nil {
                    Picker(L("Database"), selection: showsAll) {
                        Text(verbatim: database).tag(false)
                        Text(L("All Databases")).tag(true)
                    }
                    .labelsHidden()
                    .frame(maxWidth: 180)
                    .help(L("Which database's statements are listed"))
                }
                TextField(L("Search history"), text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            .padding(10)
            Divider()
            if focus != nil {
                HStack {
                    Text(L("The marked statement is shown with those that ran before and after it."))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Show Newest")) { onShowNewest() }
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
            }

            if entries.isEmpty {
                ContentUnavailableView(
                    L("No history yet"),
                    systemImage: "clock",
                    description: Text(emptyNote)
                )
                .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    list.onChange(of: focus, initial: true) { if let focus { proxy.scrollTo(focus, anchor: .center) } }
                }
            }

            Divider()
            HStack {
                Button(role: .destructive) {
                    asksToClear = true
                } label: {
                    Label(L("Clear All…"), systemImage: "trash")
                }
                .disabled(entries.isEmpty || clearsNothing)
                .help(clearsNothing ? L("Nothing tells in which database these statements ran. Choose All Databases to delete them.") : "")
                .confirmationDialog(clearing.question, isPresented: $asksToClear, titleVisibility: .visible) {
                    Button(L("Delete"), role: .destructive) { onClear() }
                    Button(L("Cancel"), role: .cancel) {}
                } message: {
                    Text(clearing.detail(isSearching: !search.isEmpty))
                }
                // A `USE` can change what the question is about.
                .onChange(of: clearing) { asksToClear = false }
                Spacer()
                Button(L("Close")) { onClose() }
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Initial page load, and reload whenever the search term changes — both
        // go through SQLite (keyset paging), not a client-side filter.
        .task { onSearch(search) }
        .onChange(of: search) { onSearch(search) }
        .onChange(of: showsAll.wrappedValue) { onSearch(search) }
        // A `USE` moved the connection.
        .onChange(of: database) { onSearch(search) }
    }

    private var emptyNote: String {
        guard let database, !showsAll.wrappedValue else { return L("Executed statements appear here") }
        guard listsUnknown else { return L("Statements that ran in “\(database)” appear here. Choose All Databases to see the others.") }
        return L("Statements that ran in “\(database)” appear here, with those whose database is not recorded. Choose All Databases to see the others.")
    }

    private var list: some View {
        List {
            ForEach(entries) { entry in
                row(entry).listRowBackground(entry.id == focus ? Color.accentColor.opacity(0.15) : nil)
            }
            if hasMore {
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                }
                .listRowSeparator(.hidden)
                .onAppear { onLoadMore() }
            }
        }
        .listStyle(.inset)
    }

    /// Whether the statement can be behind a recorded change. Its start says
    /// that, so of a long script no more is read.
    private func mayHaveChangedSchema(_ entry: QueryHistoryEntry) -> Bool {
        entry.transactionState == .saved && entry.status == ExecutedStatement.Status.success.rawValue
            && SchemaStatement.leadsWithChange(entry.sql)
    }

    /// What a stop can have left behind. The error of a write whose answer was
    /// lost says so itself, and nobody stopped that one.
    nonisolated static func note(on entry: QueryHistoryEntry) -> String? {
        guard entry.errorMessage == nil else { return nil }
        return ExecutedStatement.Status(rawValue: entry.status).flatMap { stopNote($0) }
    }

    private static func color(ofErrorOf entry: QueryHistoryEntry) -> Color {
        let isOpen = entry.status == ExecutedStatement.Status.unconfirmed.rawValue
        return isOpen ? StatusMark.uncertain.color : StatusMark.failed.color
    }

    nonisolated static func rows(_ count: Int) -> String { count == 1 ? L("1 row") : L("\(count) rows") }

    private func row(_ entry: QueryHistoryEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            StatusSymbol(mark: StatusMark(ExecutedStatement.Status(rawValue: entry.status)))
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.sql)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(2)
                    .help(entry.sql)
                HStack(spacing: 8) {
                    Text(entry.startedAt, format: .dateTime.day().month().hour().minute().second())
                    if let database = entry.databaseName {
                        Label(database, systemImage: "cylinder")
                            .lineLimit(1).truncationMode(.middle).help(L("Ran in the database \(database)"))
                            .accessibilityLabel(L("Ran in the database \(database)"))
                    } else if database != nil {
                        Text(L("Database not recorded"))
                            .help(L("Nothing tells which database this statement ran in: it is from an earlier version, or it moved the connection."))
                    }
                    Text(verbatim: "\(entry.durationMS) ms")
                    if let rowCount = entry.rowCount {
                        Text(Self.rows(rowCount))
                    }
                    if let error = entry.errorMessage {
                        Text(error).foregroundStyle(Self.color(ofErrorOf: entry)).lineLimit(1).help(error)
                    }
                    if let note = Self.note(on: entry) {
                        Text(note).foregroundStyle(StatusMark.uncertain.color).lineLimit(1).help(note)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            // Without this the line under a row starts at the text of the
            // label in it, the database.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer()
            if let onShowChange, mayHaveChangedSchema(entry) {
                Button {
                    Task { withoutChange = await onShowChange(entry) ? nil : entry.id }
                } label: {
                    Image(systemName: "clock.arrow.2.circlepath")
                }
                .buttonStyle(.borderless)
                .help(L("Show the schema change this statement made"))
                .accessibilityLabel(L("Show the schema change this statement made"))
                .popover(isPresented: Binding(get: { withoutChange == entry.id }, set: { if !$0 { withoutChange = nil } })) {
                    Text(L("No recorded change is linked to this statement. The schema may not have been read since it ran, or it changed nothing that is recorded."))
                        .frame(width: 280, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding()
                }
            }
            Button {
                onInsert(entry.sql)
            } label: {
                Image(systemName: "arrow.down.doc")
            }
            .buttonStyle(.borderless)
            .iconName(L("Insert into new SQL tab"), spoken: L("Insert into new SQL tab: \(entry.sql)"))
        }
        .padding(.vertical, 2)
    }
}
