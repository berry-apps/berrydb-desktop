import BerryDriverKit
import SwiftUI

/// The databases of a server, with what is typed to find one.
@MainActor
@Observable
final class DatabaseListModel {
    struct Row: Hashable, Identifiable {
        enum Kind { case current, listed, system, typed }

        let name: String
        let kind: Kind
        var id: Self { self }
    }

    /// The database of the window that shows the list; nil without one.
    let current: String?
    private(set) var databases: [DatabaseInfo] = []
    private(set) var isLoading = false
    /// Why the server did not give the list.
    private(set) var refusal: String?
    /// Whether the server makes a database once something is stored in it.
    let makesDatabases: Bool
    /// A typed name that the server does not list, while the list asks whether
    /// to open it.
    private(set) var asked: String?
    var search = "" {
        didSet {
            guard search != oldValue else { return }
            selection = nil
            asked = nil
        }
    }
    var showsSystem = false { didSet { selection = nil } }
    var selection: Row?
    private let read: @MainActor () async throws -> [DatabaseInfo]

    init(current: String?, makesDatabases: Bool = false, read: @escaping @MainActor () async throws -> [DatabaseInfo]) {
        self.current = current
        self.makesDatabases = makesDatabases
        self.read = read
    }

    func load() async {
        isLoading = true
        refusal = nil
        asked = nil
        defer { isLoading = false }
        do {
            databases = try await read()
        } catch {
            guard !Task.isCancelled else { return }
            databases = []
            refusal = error.localizedDescription
        }
    }

    var hasSystem: Bool { databases.contains(where: \.isSystem) }

    private var typed: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The current database is listed in any case: one of the server's own
    /// also without the switch, and one that the server does not list first.
    var rows: [Row] {
        let typed = typed
        var shown = databases.compactMap { database -> Row? in
            if isCurrent(database.name) { return Row(name: database.name, kind: .current) }
            guard showsSystem || !database.isSystem || database.name == typed else { return nil }
            return Row(name: database.name, kind: database.isSystem ? .system : .listed)
        }
        if let current, !shown.contains(where: { $0.kind == .current }) {
            shown.insert(Row(name: current, kind: .current), at: 0)
        }
        guard !typed.isEmpty else { return shown }
        shown = shown.filter { $0.name.localizedStandardContains(typed) }
        // The list can lack a database that the account may open: Azure SQL
        // Database names only the current one and `master`. While the list is
        // read, nothing tells whether it has the name.
        let isShown = typed == current || shown.contains { $0.name == typed }
        if !isShown, !isLoading { shown.append(Row(name: typed, kind: .typed)) }
        return shown
    }

    private func isCurrent(_ name: String) -> Bool {
        guard let current else { return false }
        return WorkspaceViewModel.isSame(name, current, among: databases)
    }

    /// Moves the selection with the arrow keys, from the search field.
    func select(_ step: Int) {
        let shown = rows
        guard asked == nil, !shown.isEmpty else { return }
        guard let selected = selection, let index = shown.firstIndex(of: selected) else {
            selection = step > 0 ? shown.first : shown.last
            return
        }
        selection = shown[min(max(index + step, 0), shown.count - 1)]
    }

    /// What Return takes: the selected row, or else what was found. Part of a
    /// name is no name, so a name that is not listed comes last, except where
    /// there is no list to find it in.
    var chosen: Row? {
        if let selection { return selection }
        let shown = rows, typed = typed
        guard !typed.isEmpty, !(isLoading && databases.isEmpty) else { return nil }
        if let exact = shown.first(where: { $0.name == typed && $0.kind != .typed }) { return exact }
        if refusal != nil { return shown.last }
        let other = shown.first { $0.kind != .typed && $0.kind != .current }
        return other ?? shown.first
    }

    /// The database to open for `row`. Nil for a name that the server does
    /// not list, which is asked about first.
    func choose(_ row: Row) -> String? {
        guard row.kind == .typed else { return row.name }
        asked = row.name
        return nil
    }

    /// Return, in the search field. It also answers the question.
    func submit() -> String? {
        if let asked { return asked }
        guard let chosen else { return nil }
        return choose(chosen)
    }

    func withdraw() { asked = nil }

    var question: String? {
        guard let asked else { return nil }
        let reason = refusal == nil
            ? L("The server does not list “\(asked)”.")
            : L("The databases could not be listed, so nothing tells whether “\(asked)” exists.")
        let outcome = makesDatabases
            ? L("MongoDB makes a database with the first document that is stored in it.")
            : L("Its window connects only if there is a database of this name.")
        return reason + " " + outcome
    }
}

/// The list in its popover. It is read each time it opens.
struct DatabaseListView: View {
    static let width: CGFloat = 280

    let model: DatabaseListModel
    let note: String
    /// Gets the name with the list it came from.
    let open: (String, [DatabaseInfo]) -> Void
    @FocusState private var isSearching: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            search
            Divider()
            if let refusal = model.refusal { refused(refusal) }
            if let asked = model.asked {
                question(about: asked)
            } else if model.isLoading, model.databases.isEmpty {
                ProgressView(L("Loading…")).controlSize(.small).frame(maxWidth: .infinity).padding()
            } else {
                list
            }
            Divider()
            footer
        }
        .frame(width: Self.width)
        .task {
            isSearching = true
            await model.load()
        }
    }

    private var search: some View {
        HStack(spacing: 6) {
            FilterField(
                prompt: model.refusal == nil ? L("Find a database") : L("Name of the database"),
                text: Binding(get: { model.search }, set: { model.search = $0 }), focus: $isSearching
            )
            Button {
                Task { await model.load() }
            } label: {
                Image(systemName: "arrow.clockwise").font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(model.isLoading)
            .iconName(L("Refresh Databases"))
        }
        .padding(10)
        .onKeyPress(.downArrow) {
            model.select(1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            model.select(-1)
            return .handled
        }
        .onSubmit { if let name = model.submit() { open(name, model.databases) } }
        // The keyboard stays in the field, so nothing else tells it.
        .onChange(of: model.selection) { _, row in
            if let row { AccessibilityNotification.Announcement(spoken(row)).post() }
        }
        .onChange(of: model.asked) {
            if let question = model.question { AccessibilityNotification.Announcement(question).post() }
        }
    }

    private func question(about name: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.question ?? "").font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("Cancel")) { model.withdraw() }
                Button { open(name, model.databases) } label: {
                    Text(L("Open “\(name)”")).lineLimit(1).truncationMode(.middle)
                }
            }
            .controlSize(.small)
        }
        .padding(10)
    }

    private func refused(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(L("The databases could not be listed. Type the name of one to open it."), systemImage: "exclamationmark.triangle")
            Text(verbatim: reason).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
    }

    private var list: some View {
        let chosen = model.chosen
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(model.rows) { row in
                        Button { choose(row) } label: { label(of: row, isChosen: row == chosen) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(spoken(row))
                            .accessibilityAddTraits(row == chosen ? .isSelected : [])
                    }
                }
                .padding(6)
            }
            .onChange(of: model.selection) { _, row in if let row { proxy.scrollTo(row) } }
        }
        .frame(height: min(max(CGFloat(model.rows.count) * 25 + 12, 60), 260))
    }

    private func label(of row: DatabaseListModel.Row, isChosen: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: row.kind == .typed ? "arrow.up.forward.square" : "checkmark")
                .font(.caption)
                .opacity(row.kind == .current || row.kind == .typed ? 1 : 0)
                .accessibilityHidden(true)
            Text(verbatim: title(of: row)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if row.kind == .system { Text(L("System")).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(isChosen ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .help(row.name)
    }

    private func title(of row: DatabaseListModel.Row) -> String {
        row.kind == .typed ? L("Open “\(row.name)”") : row.name
    }

    private func spoken(_ row: DatabaseListModel.Row) -> String {
        switch row.kind {
        case .current: L("\(row.name), the database of this window")
        case .system: L("\(row.name), system database")
        case .listed, .typed: title(of: row)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.hasSystem {
                Toggle(L("Show System Databases"), isOn: Binding(get: { model.showsSystem }, set: { model.showsSystem = $0 }))
                    .controlSize(.small)
            }
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
    }

    private func choose(_ row: DatabaseListModel.Row) {
        if let name = model.choose(row) { open(name, model.databases) }
    }
}

/// Names the window's database above its objects and opens the list.
struct DatabaseSwitcher: View {
    let viewModel: WorkspaceViewModel
    let open: (String, [DatabaseInfo]) -> Void

    private var name: String? { viewModel.shownDatabaseName }

    var body: some View {
        Button {
            viewModel.showsDatabaseList.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "cylinder").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(verbatim: name ?? L("Choose a Database")).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .font(BerryTheme.Typeface.sidebarRow)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 6)
        .help(L("Open another database of this server"))
        .accessibilityLabel(L("Database"))
        .accessibilityValue(name ?? "")
        .accessibilityHint(L("Open another database of this server"))
        .popover(isPresented: Binding(get: { viewModel.showsDatabaseList }, set: { viewModel.showsDatabaseList = $0 }), arrowEdge: .trailing) {
            list
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
    }

    private var list: some View {
        let current = viewModel.lostDatabase == nil ? name : nil
        return DatabaseListPopover(
            viewModel: viewModel, current: current, note: L("Another database opens in a window of its own.")
        ) { chosen, databases in
            viewModel.showsDatabaseList = false
            // The database of this window is on the screen already.
            if chosen != current { open(chosen, databases) }
        }
    }
}

/// Keeps the model of the list as long as the popover is open.
struct DatabaseListPopover: View {
    @State private var model: DatabaseListModel
    private let note: String
    private let open: (String, [DatabaseInfo]) -> Void

    init(viewModel: WorkspaceViewModel, current: String?, note: String, open: @escaping (String, [DatabaseInfo]) -> Void) {
        _model = State(initialValue: DatabaseListModel(current: current, makesDatabases: viewModel.makesDatabases) {
            try await viewModel.databasesOfServer()
        })
        self.note = note
        self.open = open
    }

    var body: some View { DatabaseListView(model: model, note: note, open: open) }
}
