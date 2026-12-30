import BerryDiagram
import BerryDriverKit
import SwiftUI

/// The tables of a diagram as a list to search, for the eye and for
/// VoiceOver, which reads a list more easily than a picture. What is selected
/// in it is selected on the canvas, and the other way.
struct DiagramOutlineView: View {
    let state: DiagramTabState
    let controls: DiagramCanvasControls
    /// Nil while no table can be added.
    let onAdd: ((DiagramAddition) -> Void)?

    private enum Focus { case search, list }
    @FocusState private var focus: Focus?

    private var finder: DiagramFinder { state.finder }

    var body: some View {
        @Bindable var finder = finder
        VStack(alignment: .leading, spacing: 0) {
            if let start = finder.pathStart.flatMap({ finder.outline?.table($0) }) { choice(from: start.ref) }
            search($finder.typed)
            Divider()
            list
        }
        .background(.background)
        .onChange(of: finder.wantsFocus, initial: true) { _, wantsFocus in
            guard wantsFocus else { return }
            focus = .search
            finder.wantsFocus = false
        }
        .onKeyPress(.escape) {
            if finder.pathStart != nil { finder.endChoosing() } else if !finder.typed.isEmpty { finder.typed = "" } else { close() }
            return .handled
        }
    }

    private func close() {
        finder.close()
        state.wantsFocus = true
    }

    private func choice(from start: TableRef) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(L("Choose the table that a path from \(start.name) leads to."))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(L("Cancel")) { finder.endChoosing() }
        }
        .font(.caption)
        .controlSize(.small)
        .padding(8)
    }

    // MARK: Searching

    private func search(_ typed: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L("Table or column name"), text: typed)
                    .textFieldStyle(.plain)
                    .focused($focus, equals: .search)
                    .onSubmit(submit)
                    .onKeyPress(.downArrow) {
                        if finder.item == nil { finder.item = finder.items.first ?? finder.absentItems.first }
                        focus = .list
                        return .handled
                    }
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(L("Close"))
                    .accessibilityLabel(L("Close"))
            }
            if let found = finder.found {
                Text(verbatim: DiagramText.found(found, current: finder.current))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(8)
    }

    /// Return goes from match to match. Where the diagram has none, it adds
    /// the first table that was found beside it.
    private func submit() {
        if finder.pathStart != nil {
            if let item = finder.items.first(where: { $0.table != finder.pathStart }) ?? finder.absentItems.first { use(item) }
        } else if let item = finder.step() {
            controls.show(item, of: state)
        } else if let item = finder.absentItems.first {
            use(item)
        }
        // A text field gives up the keyboard after Return.
        focus = .search
    }

    // MARK: The list

    /// What a person selects also goes to the canvas. What the canvas selects
    /// does not come back to it.
    private var selection: Binding<DiagramOutlineItem?> {
        Binding(get: { finder.item }, set: { item in
            finder.item = item
            if let item, finder.pathStart == nil { controls.show(item, of: state) }
        })
    }

    private var list: some View {
        ScrollViewReader { reader in
            List(selection: selection) {
                ForEach(finder.items) { row($0) }
                if let count = finder.found?.absentTotal ?? finder.outline?.absent.count, count > 0 {
                    Section { ForEach(finder.absentItems) { row($0) } } header: { absentHeader(count) }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 22)
            .focused($focus, equals: .list)
            .accessibilityLabel(L("Tables on the diagram"))
            .onKeyPress(.return) { use(finder.item) }
            .onKeyPress(.rightArrow) { open(true) }
            .onKeyPress(.leftArrow) { open(false) }
            .contextMenu(forSelectionType: DiagramOutlineItem.self) { _ in } primaryAction: { items in
                _ = use(items.first)
            }
            .onChange(of: finder.item) { _, item in
                if let item { reader.scrollTo(item) }
            }
        }
    }

    @ViewBuilder
    private func absentHeader(_ count: Int) -> some View {
        let title = L("Not on this diagram (\(count))")
        if finder.found == nil {
            Button { finder.showsAbsent.toggle() } label: {
                Label(title, systemImage: finder.showsAbsent ? "chevron.down" : "chevron.right")
            }
            .buttonStyle(.plain)
            .accessibilityValue(finder.showsAbsent ? L("expanded") : L("collapsed"))
        } else {
            Text(title)
        }
    }

    /// Return and a double click: adds a table that is not on the diagram, or
    /// takes the table for the end of a path.
    @discardableResult
    private func use(_ item: DiagramOutlineItem?) -> KeyPress.Result {
        guard let item else { return .ignored }
        if let start = finder.pathStart {
            guard item.table != start, let end = ref(of: item) else { return .handled }
            finder.endChoosing()
            finder.typed = ""
            state.showPath(from: start, to: end)
        } else if case .absent(let table) = item {
            add(table)
        } else {
            controls.show(item, of: state)
            state.wantsFocus = true
        }
        return .handled
    }

    private func ref(of item: DiagramOutlineItem) -> TableRef? {
        if case .absent(let table) = item { table } else { finder.outline?.table(item.table)?.ref }
    }

    private func add(_ table: TableRef) {
        guard let onAdd, let near = state.drawing?.start else { return }
        onAdd(.tables([table], nextTo: near))
    }

    private func open(_ isOpen: Bool) -> KeyPress.Result {
        guard finder.found == nil, finder.pathStart == nil, let table = finder.item?.table, finder.outline?.table(table) != nil else {
            return .ignored
        }
        if isOpen { finder.expanded.insert(table) } else {
            finder.expanded.remove(table)
            finder.item = .table(table)
        }
        return .handled
    }

    // MARK: Lines

    @ViewBuilder
    private func row(_ item: DiagramOutlineItem) -> some View {
        if let outline = finder.outline {
            switch item {
            case .table(let id):
                if let table = outline.table(id) { self.table(table, in: outline.model) }
            case .column(let name, let id):
                if let table = outline.table(id), let column = table.columns.first(where: { $0.name == name }) {
                    self.column(column, of: table)
                }
            case .key(let id, let table):
                if let key = outline.keys(of: table).first(where: { $0.id == id }) { self.key(key, of: table, in: outline.model) }
            case .absent(let table): absent(table)
            }
        }
    }

    private func table(_ table: DiagramTable, in model: DiagramModel) -> some View {
        let isOpen = finder.expanded.contains(table.id)
        let canOpen = finder.found == nil && finder.pathStart == nil
        return HStack(spacing: 4) {
            if canOpen {
                Button {
                    finder.expanded.formSymmetricDifference([table.id])
                } label: {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right").frame(width: 12).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
            Image(systemName: "tablecells").foregroundStyle(.secondary)
            Text(verbatim: DiagramText.name(of: table.ref, in: model)).lineLimit(1).truncationMode(.middle)
            if let mark = table.mark { PlanSign(mark: mark) }
        }
        .help(DiagramText.name(of: table.ref, in: model))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DiagramText.description(of: table, in: model))
        .accessibilityValue(!canOpen ? "" : isOpen ? L("expanded") : L("collapsed"))
        .accessibilityAction(named: isOpen ? L("Collapse") : L("Expand")) { finder.expanded.formSymmetricDifference([table.id]) }
    }

    private func column(_ column: DiagramColumn, of table: DiagramTable) -> some View {
        HStack(spacing: 4) {
            Image(systemName: column.isPrimaryKey ? "key" : column.isForeignKey ? "arrow.up.right" : "minus")
                .foregroundStyle(.secondary)
                .frame(width: 14)
            Text(verbatim: column.name).lineLimit(1).layoutPriority(1)
            if let mark = column.mark { PlanSign(mark: mark) }
            Spacer(minLength: 4)
            // A match stands without its table above it.
            Text(verbatim: finder.found == nil ? column.type : table.ref.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.leading, finder.found == nil ? 18 : 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DiagramText.description(of: column))
        .accessibilityValue(finder.found == nil ? "" : table.ref.name)
    }

    private func key(_ key: DiagramRelationship, of table: DiagramNodeID, in model: DiagramModel) -> some View {
        let isOwn = key.child == table
        let other = DiagramText.name(of: isOwn ? key.constraint.target : key.constraint.source, in: model)
        return HStack(spacing: 4) {
            Image(systemName: isOwn ? "arrow.right" : "arrow.left").foregroundStyle(.secondary).frame(width: 14)
            Text(verbatim: key.constraint.isTargetKnown || !isOwn ? other : "?").lineLimit(1).truncationMode(.middle)
            Text(verbatim: key.constraint.pairs.map(\.column).joined(separator: ", "))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)
            if let mark = key.mark { PlanSign(mark: mark) }
            if let standing = DiagramText.standing(of: key) { Text(verbatim: standing).italic().foregroundStyle(.secondary).fixedSize() }
        }
        .font(.callout)
        .padding(.leading, 18)
        .help(DiagramText.description(of: key, in: model))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DiagramText.description(of: key, in: model))
    }

    private func absent(_ table: TableRef) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "tablecells").foregroundStyle(.tertiary)
            Text(verbatim: table.name).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if finder.pathStart == nil {
                Button { add(table) } label: { Image(systemName: "plus.circle") }
                    .buttonStyle(.plain)
                    .disabled(onAdd == nil)
                    .help(L("Add to Diagram"))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(table.name)
        .accessibilityAction(named: finder.pathStart == nil ? L("Add to Diagram") : L("Show Path")) { use(.absent(table)) }
    }
}

/// Says which path is shown, and goes to the others of the same length.
struct DiagramPathBar: View {
    let state: DiagramTabState
    let path: DiagramShownPath
    let onClose: () -> Void

    var body: some View {
        let count = path.paths.paths.count
        HStack(spacing: 8) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(verbatim: path.names.joined(separator: " – "))
                .lineLimit(2)
                .truncationMode(.middle)
                .help(path.names.joined(separator: " – "))
                .accessibilityLabel(DiagramText.shown(path))
            Spacer(minLength: 4)
            if count > 1 {
                Text(L("\(path.index + 1) of \(count)")).monospacedDigit().fixedSize()
                    .help(path.paths.isCut ? L("There are more paths of this length than are listed.") : "")
                step("chevron.left", L("Previous Path"), isBack: true)
                step("chevron.right", L("Next Path"), isBack: false)
            }
            let join = state.pathJoin
            Button(L("Copy Join")) { state.copyPathJoin() }
                .disabled(join == nil)
                .help(join ?? L("The server did not say which columns these keys join."))
            Button(action: onClose) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .help(L("Close"))
                .accessibilityLabel(L("Close"))
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func step(_ image: String, _ title: String, isBack: Bool) -> some View {
        Button { state.stepPath(isBack: isBack) } label: { Image(systemName: image) }
            .disabled(!state.canChange)
            .help(title)
            .accessibilityLabel(title)
    }
}

extension DiagramText {
    static func found(_ found: DiagramOutline.Found, current: Int?, bundle: Bundle = berryModuleBundle) -> String {
        guard found.total > 0 else {
            return found.absentTotal == 0 ? localized("No matches", bundle) : localized("No matches on this diagram", bundle)
        }
        if let current { return localized("\((current + 1).formatted()) of \(found.total.formatted())", bundle) }
        return found.total == 1 ? localized("1 match", bundle) : localized("\(found.total.formatted()) matches", bundle)
    }

    static func lookingForPath(from start: TableRef, to end: TableRef, bundle: Bundle = berryModuleBundle) -> String {
        localized("Looking for a path from \(start.name) to \(end.name)…", bundle)
    }

    static func noPath(from start: TableRef, to end: TableRef, on driver: DriverID, bundle: Bundle = berryModuleBundle) -> String {
        hidesKeys(driver)
            ? localized("No chain of foreign keys that this account can see connects \(start.name) and \(end.name).", bundle)
            : localized("No chain of foreign keys connects \(start.name) and \(end.name).", bundle)
    }

    static func pathNotRead(_ reason: String, bundle: Bundle = berryModuleBundle) -> String {
        localized("The foreign keys were not read. \(reason)", bundle)
    }

    static func shown(_ path: DiagramShownPath, bundle: Bundle = berryModuleBundle) -> String {
        let count = path.paths.paths.count
        let tables = path.names.joined(separator: ", ")
        return count == 1
            ? localized("Path over \(tables)", bundle) : localized("Path \(path.index + 1) of \(count) over \(tables)", bundle)
    }

    static func joinCopied(tableCount: Int, bundle: Bundle = berryModuleBundle) -> String {
        localized("Join of \(tableCount) tables copied.", bundle)
    }

    /// - Parameter isOnly: whether there is no diagram, for there is nothing
    ///   else in the statement.
    static func unknownNames(_ names: [String], isOnly: Bool = false, bundle: Bundle = berryModuleBundle) -> String {
        guard !names.isEmpty else { return localized("The statement names no table.", bundle) }
        let list = names.joined(separator: ", ")
        return isOnly
            ? localized("No diagram was opened. These names in the statement are not tables of this database: \(list).", bundle)
            : localized("Not on the diagram, because they are not tables of this database: \(list).", bundle)
    }
}
