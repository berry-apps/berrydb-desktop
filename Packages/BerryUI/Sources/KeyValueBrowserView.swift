import BerryKeyValueKit
import SwiftUI

/// Redis key browser — the key-value sibling of
/// `CollectionTabView` (Mongo/Qdrant), but much simpler: no collections, no
/// tabs, just a `SCAN`-paginated key list (never `KEYS`) and a per-type
/// value viewer. Shown directly as the main content when a key-value session
/// is active (`WorkspaceView.detailContent`), bypassing the tab/pane system
/// entirely — there's nothing to open side by side for one flat key space.
struct KeyValueBrowserView: View {
    let capabilities: KeyValueCapabilities
    /// The database the connection actually opened on (`KeyValueSession.database`)
    /// — seeds the live switcher below so it starts in sync, not always at 0.
    let initialDatabase: Int
    let onScan: (_ pattern: String, _ cursor: String?) async throws -> KeyValueScanPage
    let onGet: (_ key: String) async throws -> KeyValueValue
    let onTTL: (_ key: String) async -> TimeInterval?
    /// Preview text the user sees before confirming a write/delete — a
    /// literal redis-cli-style command string, same "always show the native
 /// command" rule as `DataSourceCommandPreview`.
    let preview: (KeyValueChangeSet) -> String
    let onWrite: (KeyValueChangeSet) async -> String?
    /// Switches the numbered database (0–15) without reconnecting — shown
    /// only when `capabilities.numberedDatabases` (v1 gap closed:
 /// used to require reconnecting via
    /// `ConnectionSheet` to change database).
    let onSelectDatabase: (Int) async -> String?

    @State private var pattern = ""
    @State private var entries: [KeyValueEntry] = []
    @State private var nextCursor: String?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var selectedKey: String?
    @State private var showNewKeySheet = false
    @State private var deletingKey: String?
    @State private var currentDatabase: Int
    /// Guards the picker-revert-on-failure path below from re-triggering
    /// `onSelectDatabase` a second time for the same failed switch — setting
    /// `currentDatabase` back to `oldValue` is itself a state change and
    /// would otherwise fire `onChange` again.
    @State private var isRevertingDatabase = false
    /// The list still shows the keys of the database that is being left.
    @State private var isSwitchingDatabase = false

    init(
        capabilities: KeyValueCapabilities,
        initialDatabase: Int,
        onScan: @escaping (_ pattern: String, _ cursor: String?) async throws -> KeyValueScanPage,
        onGet: @escaping (_ key: String) async throws -> KeyValueValue,
        onTTL: @escaping (_ key: String) async -> TimeInterval?,
        preview: @escaping (KeyValueChangeSet) -> String,
        onWrite: @escaping (KeyValueChangeSet) async -> String?,
        onSelectDatabase: @escaping (Int) async -> String?
    ) {
        self.capabilities = capabilities
        self.initialDatabase = initialDatabase
        self.onScan = onScan
        self.onGet = onGet
        self.onTTL = onTTL
        self.preview = preview
        self.onWrite = onWrite
        self.onSelectDatabase = onSelectDatabase
        _currentDatabase = State(initialValue: initialDatabase)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                keyList
                    .frame(minWidth: 260, idealWidth: 360, maxHeight: .infinity)
                valueDetail
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
            .scrollsSideways(under: 600)
            .disabled(isSwitchingDatabase)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task { await runScan(reset: true) }
        .onChange(of: currentDatabase) { oldValue, newValue in
            isSwitchingDatabase = !isRevertingDatabase
            Task { await switchDatabase(from: oldValue, to: newValue) }
        }
        .sheet(isPresented: $showNewKeySheet) {
            NewKeyValueSheet(
                preview: preview,
                onCreate: { change in
                    let error = await onWrite(change)
                    if error == nil { await runScan(reset: true) }
                    return error
                },
                onClose: { showNewKeySheet = false }
            )
        }
    }

    /// Deletes `key` through `onWrite`, which asks before it where the
    /// protection policy says so; the view shows no confirmation of its own,
    /// so every write to the store is confirmed in one place. A declined
    /// confirmation comes back as an error and leaves the list as it is.
    private func delete(_ key: String) async {
        guard deletingKey == nil else { return }
        deletingKey = key
        defer { deletingKey = nil }
        if let error = await onWrite(.delete(key: key)) {
            loadError = error
            return
        }
        if selectedKey == key { selectedKey = nil }
        await runScan(reset: true)
    }

    private var header: some View {
        KeyValueToolbarLayout {
            databasePicker
            scanControls.disabled(isSwitchingDatabase)
            newKeyButton.disabled(isSwitchingDatabase)
        }
        .padding(10)
    }

    private var databasePicker: some View {
        HStack {
            Image(systemName: "memorychip").accessibilityHidden(true)
            Text(L("Keys")).font(.headline)
            if capabilities.numberedDatabases {
                Picker(L("Database"), selection: $currentDatabase) {
                    ForEach(0..<16) { index in
                        Text(verbatim: "DB \(index)").tag(index)
                    }
                }
                .labelsHidden()
                .accessibilityLabel(L("Database"))
                .frame(width: 100)
                // A reload that was running when the switch began ends first.
                .disabled(isLoading || isSwitchingDatabase)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var scanControls: some View {
        HStack {
            TextField(L("Pattern (e.g. user:*)"), text: $pattern)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, idealWidth: 220, maxWidth: 220)
                .onSubmit { Task { await runScan(reset: true) } }
            Button {
                Task { await runScan(reset: true) }
            } label: {
                Label(L("Scan"), systemImage: "arrow.clockwise")
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var newKeyButton: some View {
        if capabilities.write {
            Button { showNewKeySheet = true } label: {
                Label(L("New Key…"), systemImage: "plus")
            }
            .fixedSize()
            .startsWrite()
        }
    }

    private var keyList: some View {
        VStack(spacing: 0) {
            // With keys in the list, a refused delete or switch would
            // otherwise look like nothing happened.
            if let loadError, !entries.isEmpty {
                Text(loadError)
                    .font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                Divider()
            }
            keys
        }
    }

    @ViewBuilder
    private var keys: some View {
        if isLoading && entries.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError, entries.isEmpty {
            ContentUnavailableView(L("Scan failed"), systemImage: "xmark.octagon", description: Text(loadError))
        } else if entries.isEmpty {
            ContentUnavailableView(L("No keys"), systemImage: "memorychip", description: Text(L("Matching keys appear here")))
        } else {
            List(selection: $selectedKey) {
                ForEach(entries, id: \.key) { entry in
                    HStack {
                        Text(entry.key).lineLimit(1).truncationMode(.middle)
                            .help(entry.key)
                        Spacer()
                        Text(entry.type.rawValue)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        if capabilities.write {
                            Button(role: .destructive) {
                                Task { await delete(entry.key) }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .iconName(L("Delete"), spoken: L("Delete \(entry.key)"))
                            .disabled(deletingKey != nil)
                            .startsWrite()
                        }
                    }
                    .tag(entry.key)
                }
                if nextCursor != nil {
                    Button(isLoading ? L("Loading…") : L("Load More")) {
                        Task { await runScan(reset: false) }
                    }
                    .disabled(isLoading)
                }
            }
        }
    }

    @ViewBuilder
    private var valueDetail: some View {
        if let selectedKey {
            KeyValueDetailView(
                key: selectedKey, canWrite: capabilities.write,
                onGet: onGet, onTTL: onTTL, preview: preview, onWrite: onWrite
            )
        } else {
            ContentUnavailableView(
                L("Select a key"),
                systemImage: "memorychip",
                description: Text(L("Pick a key from the list to see its value"))
            )
        }
    }

    private func runScan(reset: Bool) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await onScan(pattern, reset ? nil : nextCursor)
            if reset {
                entries = page.entries
            } else {
                entries.append(contentsOf: page.entries)
            }
            nextCursor = page.nextCursor
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func switchDatabase(from oldValue: Int, to newValue: Int) async {
        guard oldValue != newValue else { return }
        if isRevertingDatabase {
            isRevertingDatabase = false
            return
        }
        isLoading = true
        defer { isSwitchingDatabase = false }
        let error = await onSelectDatabase(newValue)
        isLoading = false
        if let error {
            loadError = error
            // The switch failed server-side — snap the picker back so it
            // doesn't silently claim a database the connection isn't on.
            // `isRevertingDatabase` stops this from re-triggering the call.
            isRevertingDatabase = true
            currentDatabase = oldValue
            return
        }
        // A different database is an entirely different key space — the old
        // list/selection would otherwise show keys from the database that's
        // no longer selected.
        selectedKey = nil
        entries = []
        nextCursor = nil
        isSwitchingDatabase = false
        await runScan(reset: true)
    }
}

/// Loads and renders one key's value, typed per Redis's own data model.
/// Collection types (hash/list/set/zset/stream) get inline add/remove
/// affordances when `canWrite` — each edit goes through the same
/// preview-before-apply `onWrite` path as string SET/DEL, then reloads
/// the value so the view always reflects what the server actually holds.
private struct KeyValueDetailView: View {
    let key: String
    let canWrite: Bool
    let onGet: (String) async throws -> KeyValueValue
    let onTTL: (String) async -> TimeInterval?
    let preview: (KeyValueChangeSet) -> String
    let onWrite: (KeyValueChangeSet) async -> String?

    @State private var value: KeyValueValue?
    @State private var ttl: TimeInterval?
    @State private var loadError: String?
    @State private var isLoading = false
    @State private var writeError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(key).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Spacer()
                if let ttl {
                    Label(L("TTL \(Int(ttl))s"), systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if isLoading {
                        ProgressView()
                    } else if let loadError {
                        Text(loadError).foregroundStyle(.red)
                    } else if let value {
                        valueView(value)
                    }
                    if let writeError {
                        Text(writeError).font(.caption).foregroundStyle(.red)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .id(key)
        .task(id: key) { await load() }
    }

    @ViewBuilder
    private func valueView(_ value: KeyValueValue) -> some View {
        switch value {
        case .none:
            Text(L("(key does not exist)")).foregroundStyle(.secondary)
        case .string(let s):
            Text(s).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .hash(let fields):
            HashEditor(key: key, fields: fields, canWrite: canWrite, preview: preview, apply: apply)
        case .list(let items):
            ListEditor(key: key, items: items, canWrite: canWrite, preview: preview, apply: apply)
        case .set(let members):
            SetEditor(key: key, members: members, canWrite: canWrite, preview: preview, apply: apply)
        case .sortedSet(let members):
            SortedSetEditor(key: key, members: members, canWrite: canWrite, preview: preview, apply: apply)
        case .stream(let messages):
            StreamEditor(key: key, messages: messages, canWrite: canWrite, preview: preview, apply: apply)
        }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            value = try await onGet(key)
            ttl = await onTTL(key)
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func apply(_ change: KeyValueChangeSet) async {
        writeError = await onWrite(change)
        // An item is refused when the list is not as shown any more.
        if case .listRemove = change { return await load() }
        if writeError == nil { await load() }
    }
}

/// Shared shape for a "field/value" (or "member/score") add row followed by
/// an Add button, with the literal command previewed once both inputs are
/// non-empty — same rule `NewKeyValueSheet` already follows for the string case.
private struct AddRow: View {
    let placeholder1: String
    let placeholder2: String?
    let previewText: String?
    let isAddable: Bool
    /// Whether the value shown for the same name is replaced.
    var replaces = false
    @Binding var field1: String
    @Binding var field2: String
    let onAdd: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField(placeholder1, text: $field1).textFieldStyle(.roundedBorder)
                if let placeholder2 {
                    TextField(placeholder2, text: $field2).textFieldStyle(.roundedBorder)
                }
                Button(replaces ? L("Replace") : L("Add")) { Task { await onAdd() } }
                    .disabled(!isAddable)
                    .startsWrite()
            }
            if let previewText {
                Text(previewText).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
    }
}

private struct HashEditor: View {
    let key: String
    let fields: [KeyValueField]
    let canWrite: Bool
    let preview: (KeyValueChangeSet) -> String
    let apply: (KeyValueChangeSet) async -> Void

    @State private var newField = ""
    @State private var newValue = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading) {
                ForEach(Array(fields.sorted { $0.name < $1.name }.enumerated()), id: \.offset) { _, field in
                    GridRow {
                        Text(field.name).fontWeight(.semibold)
                        Text(field.value)
                        if canWrite {
                            Button(role: .destructive) {
                                Task { await apply(.hashFieldDelete(key: key, field: field.name)) }
                            } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .iconName(L("Delete"), spoken: L("Delete \(field.name)"))
                            .startsWrite()
                        }
                    }
                }
            }
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)

            if canWrite {
                AddRow(
                    placeholder1: L("Field"), placeholder2: L("Value"),
                    previewText: canAdd ? preview(.hashFieldSet(key: key, field: newField, value: newValue)) : nil,
                    isAddable: canAdd, replaces: fields.contains { $0.name == newField },
                    field1: $newField, field2: $newValue
                ) {
                    await apply(.hashFieldSet(key: key, field: newField, value: newValue))
                    newField = ""; newValue = ""
                }
            }
        }
    }

    private var canAdd: Bool { !newField.trimmingCharacters(in: .whitespaces).isEmpty }
}

private struct ListEditor: View {
    let key: String
    let items: [String]
    let canWrite: Bool
    let preview: (KeyValueChangeSet) -> String
    let apply: (KeyValueChangeSet) async -> Void

    @State private var newValue = ""
    @State private var end: ListEnd = .tail

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack {
                        Text("\(index). \(item)").font(.system(.body, design: .monospaced))
                        if canWrite {
                            Spacer()
                            Button(role: .destructive) {
                                Task { await apply(.listRemove(key: key, index: index, value: item)) }
                            } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .iconName(L("Delete"), spoken: L("Delete \(item)"))
                            .startsWrite()
                        }
                    }
                }
            }
            .textSelection(.enabled)

            if canWrite {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        TextField(L("Value"), text: $newValue).textFieldStyle(.roundedBorder)
                        Picker("", selection: $end) {
                            Text(L("Head")).tag(ListEnd.head)
                            Text(L("Tail")).tag(ListEnd.tail)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 120)
                        Button(L("Push")) {
                            Task {
                                await apply(.listPush(key: key, value: newValue, end: end))
                                newValue = ""
                            }
                        }
                        .disabled(newValue.isEmpty)
                        .startsWrite()
                    }
                    if !newValue.isEmpty {
                        Text(preview(.listPush(key: key, value: newValue, end: end)))
                            .font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct SetEditor: View {
    let key: String
    let members: [String]
    let canWrite: Bool
    let preview: (KeyValueChangeSet) -> String
    let apply: (KeyValueChangeSet) async -> Void

    @State private var newMember = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FlowChips(items: members.sorted(), onRemove: canWrite ? { member in
                Task { await apply(.setRemove(key: key, member: member)) }
            } : nil)

            if canWrite {
                AddRow(
                    placeholder1: L("Member"), placeholder2: nil,
                    previewText: newMember.isEmpty ? nil : preview(.setAdd(key: key, member: newMember)),
                    isAddable: !newMember.isEmpty, field1: $newMember, field2: .constant("")
                ) {
                    await apply(.setAdd(key: key, member: newMember))
                    newMember = ""
                }
            }
        }
    }
}

private struct SortedSetEditor: View {
    let key: String
    let members: [SortedSetMember]
    let canWrite: Bool
    let preview: (KeyValueChangeSet) -> String
    let apply: (KeyValueChangeSet) async -> Void

    @State private var newMember = ""
    @State private var newScore = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading) {
                ForEach(members, id: \.member) { member in
                    GridRow {
                        Text(member.member).fontWeight(.semibold)
                        Text(String(member.score))
                        if canWrite {
                            Button(role: .destructive) {
                                Task { await apply(.sortedSetRemove(key: key, member: member.member)) }
                            } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .iconName(L("Delete"), spoken: L("Delete \(member.member)"))
                            .startsWrite()
                        }
                    }
                }
            }
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)

            if canWrite {
                AddRow(
                    placeholder1: L("Member"), placeholder2: L("Score"),
                    previewText: canAdd ? preview(.sortedSetAdd(key: key, member: newMember, score: Double(newScore) ?? 0)) : nil,
                    isAddable: canAdd, replaces: members.contains { $0.member == newMember },
                    field1: $newMember, field2: $newScore
                ) {
                    guard let score = Double(newScore) else { return }
                    await apply(.sortedSetAdd(key: key, member: newMember, score: score))
                    newMember = ""; newScore = ""
                }
            }
        }
    }

    private var canAdd: Bool {
        !newMember.trimmingCharacters(in: .whitespaces).isEmpty && Double(newScore) != nil
    }
}

private struct StreamEditor: View {
    let key: String
    let messages: [KeyValueStreamEntry]
    let canWrite: Bool
    let preview: (KeyValueChangeSet) -> String
    let apply: (KeyValueChangeSet) async -> Void

    @State private var newField = ""
    @State private var newValue = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(messages, id: \.id) { message in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.id).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                        ForEach(Array(message.fields.enumerated()), id: \.offset) { _, field in
                            Text("\(field.name): \(field.value)")
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                }
            }
            .textSelection(.enabled)

            // Entry deletion (XDEL) is deferred — streams are typically
 // append-only/trimmed logs, not row-edited.
            if canWrite {
                AddRow(
                    placeholder1: L("Field"), placeholder2: L("Value"),
                    previewText: canAdd ? preview(.streamAdd(key: key, field: newField, value: newValue)) : nil,
                    isAddable: canAdd, field1: $newField, field2: $newValue
                ) {
                    await apply(.streamAdd(key: key, field: newField, value: newValue))
                    newField = ""; newValue = ""
                }
            }
        }
    }

    private var canAdd: Bool { !newField.trimmingCharacters(in: .whitespaces).isEmpty }
}

/// Wrapping chip layout for a set's members — no ordering to preserve,
/// unlike a list. `onRemove`, when non-nil, adds a right-click "Remove"
/// action per chip (a chip has no room for an inline trash button).
private struct FlowChips: View {
    let items: [String]
    var onRemove: ((String) -> Void)?

    var body: some View {
        // A simple wrap using LazyVGrid's adaptive columns — sets are
        // typically small (Redis set browsing isn't paginated in v1), so a
        // hand-rolled flow layout isn't worth the complexity here.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.self) { item in
                Text(item)
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .contextMenu {
                        if let onRemove {
                            Button(L("Remove"), role: .destructive) { onRemove(item) }.startsWrite()
                        }
                    }
            }
        }
    }
}

/// Reflows one set of controls so resizing preserves the pattern field and its editor.
private struct KeyValueToolbarLayout: Layout {
    private let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let width = proposal.width ?? sizes.reduce(0) { $0 + $1.width } + spacing * 2
        let wraps = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1)) > width
        let firstHeight = max(sizes.first?.height ?? 0, sizes.count > 2 ? sizes[2].height : 0)
        return CGSize(width: width, height: wraps
            ? firstHeight + spacing + (sizes.count > 1 ? sizes[1].height : 0)
            : sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 2 else { return }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let wraps = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(sizes.count - 1) > bounds.width
        let firstHeight = max(sizes[0].height, sizes.count > 2 ? sizes[2].height : 0)
        let height = wraps ? firstHeight : sizes.map(\.height).max() ?? 0
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + height / 2),
                          anchor: .leading, proposal: ProposedViewSize(sizes[0]))
        subviews[1].place(at: CGPoint(
            x: wraps ? bounds.minX : bounds.minX + sizes[0].width + spacing,
            y: wraps ? bounds.minY + firstHeight + spacing : bounds.minY + height / 2
        ), anchor: wraps ? .topLeading : .leading,
           proposal: ProposedViewSize(width: min(sizes[1].width, bounds.width), height: sizes[1].height))
        if subviews.count > 2 {
            subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.minY + height / 2),
                              anchor: .trailing, proposal: ProposedViewSize(sizes[2]))
        }
    }
}
