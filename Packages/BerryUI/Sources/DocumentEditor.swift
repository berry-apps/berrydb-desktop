import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Observation

/// One document in its sheet: its fields or its text, what was changed of it,
/// the review of that, and what the server answered. A value is only ever
/// replaced by one of its own type, unless another type is chosen for it.
@MainActor
@Observable
final class DocumentEditor: Identifiable {
    enum Mode: Hashable { case fields, text }

    let collection: CollectionTabState
    /// Whether anything can be changed. It can end while the sheet is open.
    var canWrite: Bool
    /// The document as the server had it; nil for a new one.
    private(set) var opened: BerryDocument?
    private(set) var mode: Mode
    /// Why the last step was not made, until the next one.
    private(set) var message: String?
    /// Whether the sheet has nothing left to do.
    private(set) var isFinished = false

    var kind: DataSourceKind { collection.kind }
    var isNew: Bool { opened == nil }

    init(_ document: BerryDocument, isNew: Bool, canWrite: Bool, collection: CollectionTabState) {
        self.collection = collection
        self.canWrite = canWrite
        opened = isNew ? nil : document
        mode = isNew ? .text : .fields
        version = Self.version(of: document, isNew: isNew, kind: collection.kind, revision: 0)
        if isNew { takeText() }
        rows = makeRows()
    }

    // MARK: Versions

    /// The document after a step, with what the tree showed of it.
    private struct Version: UndoState {
        /// Compared in place of the document, which can hold megabytes.
        let revision: Int
        let document: BerryDocument
        /// How many fields and items the step copied. The others are shared
        /// with the version before.
        let size: Int
        /// The fields that are open, and how many of the values in each are
        /// shown. The document itself has the empty path.
        var open: [[Int]: Int]
        /// Added items that are shown although they are past the end of what
        /// is shown of their list.
        var shownPast: Set<[Int]> = []
        var selection: [Int]?

        static func == (one: Version, other: Version) -> Bool { one.revision == other.revision }
    }

    private var version: Version {
        didSet {
            if version != oldValue || version.open != oldValue.open { rows = makeRows() }
        }
    }
    @ObservationIgnored private var lastRevision = 0
    /// The version that was opened.
    private var openedRevision = 0
    private var history = UndoHistory<Version>()

    var document: BerryDocument { version.document }

    var hasChanges: Bool {
        version.revision != openedRevision || (mode == .text && isTextEdited) || openValue?.hasChanges == true
    }

    private static func version(of document: BerryDocument, isNew: Bool, kind: DataSourceKind, revision: Int) -> Version {
        var document = kind == .document ? document : sortedByName(document)
        var open: [[Int]: Int] = [[]: childrenShown]
        if !isNew, let name = DocumentEdit.fieldsPart(of: kind), case .object(var parts) = document {
            // A point without a payload has a place for one.
            let index = parts.firstIndex { $0.0 == name } ?? parts.count
            if index == parts.count {
                parts.append((name, .object([])))
            } else if parts[index].1 == .null {
                parts[index].1 = .object([])
            }
            document = .object(parts)
            open[[index]] = childrenShown
        }
        return Version(revision: revision, document: document, size: 1, open: open, selection: nil)
    }

    /// The fields of plain JSON have no order, and are read in another one
    /// each time.
    nonisolated private static func sortedByName(_ value: BerryDocument) -> BerryDocument {
        switch value {
        case .array(let items): return .array(items.map(sortedByName))
        case .object(let fields):
            let sorted = fields.sorted { $0.0 < $1.0 }
            return .object(sorted.map { ($0.0, sortedByName($0.1)) })
        default: return value
        }
    }

    private func take(_ step: String, _ document: BerryDocument, size: Int, open: [[Int]: Int], shownPast: Set<[Int]> = [], selection: [Int]?) {
        lastRevision += 1
        let new = Version(
            revision: lastRevision, document: document, size: size, open: open, shownPast: shownPast, selection: selection
        )
        history.add(step, from: version, to: new)
        version = new
        message = nil
    }

    /// Changes what is at `path`; nil removes it.
    private func change(
        _ step: String, at path: [Int], open: [[Int]: Int]? = nil, shownPast: Set<[Int]>? = nil, selection: [Int]? = nil,
        _ change: (BerryDocument) -> BerryDocument?
    ) {
        var size = 1
        for depth in path.indices { size += Self.count(document.value(at: Array(path.prefix(depth)))) }
        take(
            step, document.changing(at: path, change), size: size, open: open ?? version.open,
            shownPast: shownPast ?? version.shownPast, selection: selection ?? version.selection
        )
    }

    private static func count(_ value: BerryDocument?) -> Int {
        switch value {
        case .object(let fields)?: fields.count
        case .array(let items)?: items.count
        default: 0
        }
    }

    nonisolated private static func countAll(_ value: BerryDocument) -> Int {
        switch value {
        case .object(let fields): fields.reduce(1) { $0 + countAll($1.1) }
        case .array(let items): items.reduce(1) { $0 + countAll($1) }
        default: 1
        }
    }

    // MARK: Undo

    private var canUndo: Bool { canWrite && mode == .fields && openValue == nil && input == nil }
    var undoName: String? { canUndo ? history.undoName : nil }
    var redoName: String? { canUndo ? history.redoName : nil }

    func undo() {
        guard canUndo, let old = history.undo(from: version) else { return }
        version = old
    }

    func redo() {
        guard canUndo, let new = history.redo(from: version) else { return }
        version = new
    }

    // MARK: Rows

    /// One line of the tree.
    struct Row: Identifiable, Equatable {
        enum Content: Equatable {
            case value(text: String, type: String)
            /// In place of this many values that are not shown yet.
            case more(Int)
        }

        /// The positions from the document down to the value.
        let id: [Int]
        /// The name of a field, or the position of an item.
        let name: String
        let content: Content
        /// Nil for a value that has none inside.
        let isOpen: Bool?
        /// Why it cannot change.
        let lock: String?
    }

    /// Only of what is open, so that a large document costs what is shown.
    private(set) var rows: [Row] = []

    /// Values of one object or list that are shown at once.
    static let childrenShown = 200
    /// The characters of a value that a row shows.
    nonisolated static let longestText = 200

    var selection: [Int]? {
        get { version.selection }
        set { version.selection = newValue }
    }

    private func makeRows() -> [Row] {
        var rows: [Row] = []
        func add(_ value: BerryDocument, named name: String, at path: [Int], lock: String?) {
            let hasChildren = switch value {
            case .object, .array: true
            default: false
            }
            let shown = version.open[path]
            let text = pointID(value, at: path)?.text ?? Self.line(value)
            let content = Row.Content.value(text: text, type: DocumentValueType.title(of: value, kind: kind))
            rows.append(Row(id: path, name: name, content: content, isOpen: hasChildren ? shown != nil : nil, lock: lock))
            if let shown { addChildren(of: value, at: path, first: shown, lock: lock) }
        }
        func addChild(_ index: Int, of value: BerryDocument, at path: [Int], lock: String?) {
            switch value {
            case .object(let fields):
                let own = path.isEmpty ? self.lock(ofField: fields[index].0) : lock
                add(fields[index].1, named: fields[index].0, at: path + [index], lock: own)
            case .array(let items): add(items[index], named: String(index), at: path + [index], lock: lock)
            default: return
            }
        }
        func addChildren(of value: BerryDocument, at path: [Int], first: Int, lock: String?) {
            let count = Self.count(value)
            for index in 0..<min(first, count) { addChild(index, of: value, at: path, lock: lock) }
            guard count > first else { return }
            let past = version.shownPast.filter { $0.count == path.count + 1 && $0.starts(with: path) }
                .compactMap(\.last).filter { $0 >= first && $0 < count }.sorted()
            let rest = count - first - past.count
            // No value has this position, so nothing can be done to one.
            if rest > 0 { rows.append(Row(id: path + [-1], name: "", content: .more(rest), isOpen: nil, lock: nil)) }
            for index in past { addChild(index, of: value, at: path, lock: lock) }
        }
        addChildren(of: document, at: [], first: version.open[[]] ?? Self.childrenShown, lock: nil)
        return rows
    }

    /// `value` in one line, without the rest of a long one.
    nonisolated static func line(_ value: BerryDocument) -> String {
        switch value {
        case .object(let fields): return L("Fields: \(fields.count)")
        case .array(let items): return L("Items: \(items.count)")
        default: break
        }
        let text = value.gridCellString
        let start = text.prefix(longestText)
        let line = String(start.map { $0.isNewline ? " " : $0 })
        return start.endIndex < text.endIndex ? line + "…" : line
    }

    func toggle(_ path: [Int]) {
        guard version.open[path] != nil else {
            version.open[path] = Self.childrenShown
            return
        }
        func isInside(_ other: [Int]) -> Bool { other.count > path.count && other.starts(with: path) }
        // The row of the input goes away, and its end would not be told.
        if let input, isInside(input.path) { inputEnded(.left) }
        version.open[path] = nil
        // The toolbar changes what is chosen, which has to be on the screen.
        if let selection, isInside(selection) { self.selection = path }
    }

    func showMore(below row: Row) {
        guard case .more = row.content else { return }
        version.open[Array(row.id.dropLast()), default: 0] += Self.childrenShown
    }

    /// Right opens a value and Left closes it, or goes to the one it is in.
    func move(into: Bool) -> Bool {
        guard let selection, let row = rows.first(where: { $0.id == selection }) else { return false }
        if row.isOpen == !into {
            toggle(selection)
        } else if !into, selection.count > 1 {
            self.selection = Array(selection.dropLast())
        } else {
            return false
        }
        return true
    }

    // MARK: What can change

    /// Why the field of this name, directly in the document, is fixed.
    private func lock(ofField name: String) -> String? {
        guard !isNew else { return nil }
        switch (kind, name) {
        case (.document, "_id"): return L("The _id of a document cannot change. To use another one, insert a new document.")
        case (.document, _), (.search, "_source"), (.vector, "payload"): return nil
        case (.vector, "vector"): return L("A vector is edited in the text.")
        case (.vector, "id"): return L("The id of a point cannot change. To use another one, insert a new point.")
        case (.search, _), (.vector, _): return L("The server adds this value, so it cannot change here.")
        }
    }

    private func lock(at path: [Int]) -> String? {
        guard let first = path.first, case .object(let fields) = document, fields.indices.contains(first) else { return nil }
        return lock(ofField: fields[first].0)
    }

    /// Why the chosen value is fixed.
    var lockOfSelection: String? { canWrite ? selection.flatMap { lock(at: $0) } : nil }

    /// Whether the value at `path` can be another one.
    func canChange(_ path: [Int]) -> Bool {
        canWrite && !path.isEmpty && document.value(at: path) != nil && lock(at: path) == nil && !isFrame(path)
    }

    /// Whether `path` is the part of a hit or a point that holds its fields.
    private func isFrame(_ path: [Int]) -> Bool { path.count == 1 && !isNew && kind != .document }

    func canRename(_ path: [Int]) -> Bool {
        guard canChange(path), case .object? = document.value(at: Array(path.dropLast())) else { return false }
        return true
    }

    // MARK: Values

    /// Whether the value at `path` is the id of a point. A field of that name
    /// in the payload is none.
    private func isPointID(_ path: [Int]) -> Bool { kind == .vector && path.count == 1 && name(at: path) == "id" }

    /// The id of a point as the server has it: in a document the upper half
    /// of the numbers is negative.
    private func pointID(_ value: BerryDocument, at path: [Int]) -> PointID? {
        isPointID(path) ? PointID(value) : nil
    }

    private static let dates = ColumnInput(catalogType: "timestamp(3) with time zone", driver: .postgres, isNullable: false)

    /// What is entered for a row, in the input of the grid.
    struct RowInput {
        enum Part { case name, value }
        let path: [Int]
        let part: Part
        let model: CellInputModel
    }

    private(set) var input: RowInput?
    /// The field that was just added, while its name is asked for.
    private var added: [Int]?

    /// Opens what a value of its type is entered with. A long value, or one
    /// that cannot change, is shown as a whole.
    func open(_ path: [Int]) {
        guard input == nil, openValue == nil, let value = document.value(at: path) else { return }
        let type = DocumentValueType(of: value, kind: kind)
        switch type {
        case .object, .array:
            toggle(path)
            return
        default: break
        }
        guard canChange(path), Self.isShort(value, type) else {
            openAsText(path)
            return
        }
        let form: CellInput = switch type {
        case .boolean: .boolean
        case .date: Self.dates.input
        default: .text
        }
        let text = type == .null ? nil : pointID(value, at: path)?.text ?? DocumentValueType.text(of: value)
        self.input = RowInput(path: path, part: .value, model: CellInputModel(
            column: name(at: path), input: form, opened: text, takesNull: true
        ) { [weak self] answer in
            switch answer {
            case .text(let text): self?.enter(text, at: path)
            case .null: self?.setType(.null, at: path)
            // A document has no default and no foreign key.
            case .useDefault, .key: nil
            }
        })
    }

    private static func isShort(_ value: BerryDocument, _ type: DocumentValueType) -> Bool {
        switch type {
        case .other: return false
        case .string:
            guard case .string(let text) = value else { return false }
            return text.utf8.count <= longestText && !text.contains(where: \.isNewline)
        default: return true
        }
    }

    /// Replaces a value by the one `text` stands for in its type. Returns why
    /// it was not. In place of null any value can be written, as JSON.
    func enter(_ text: String, at path: [Int]) -> String? {
        guard canChange(path), let value = document.value(at: path) else { return ReadOnlyText.reason }
        if isPointID(path) {
            guard let id = PointID(text) else { return QdrantQueryError.unreadablePoint.localizedDescription }
            if !id.document.isStored(like: value) { change(L("Edit Value"), at: path) { _ in id.document } }
            return nil
        }
        let type = DocumentValueType(of: value, kind: kind)
        let read: BerryDocument?
        switch type {
        case .null: read = try? self.read(text)
        case .date:
            let moment = try? Self.dates.entered(text)
            read = type.value(of: moment ?? text, kind: kind)
        default: read = type.value(of: text, kind: kind)
        }
        guard let new = read else { return Self.refusal(of: text, type: type, kind: kind) }
        if !new.isStored(like: value) { change(L("Edit Value"), at: path) { _ in new } }
        return nil
    }

    private static func refusal(of text: String, type: DocumentValueType, kind: DataSourceKind) -> String {
        let text = text.count > 100 ? String(text.prefix(100)) + "…" : text
        guard type != .null else { return L("“\(text)” is not a value in JSON. Write it like \"text\", 42 or true.") }
        return L("“\(text)” is not a value of the type \(type.title(for: kind)). Write it like \(type.example).")
    }

    private func read(_ text: String) throws -> BerryDocument {
        if kind == .document { return try ExtendedJSON.valueTyped(text, replacing: document) }
        return try ExtendedJSON.read(text, as: .plainJSON)
    }

    /// A type in the menu of a value.
    struct TypeChoice: Identifiable {
        let id: DocumentValueType
        /// Whether the value stays what it says.
        let isPossible: Bool
    }

    func types(at path: [Int]) -> [TypeChoice] {
        guard canChange(path), let value = document.value(at: path) else { return [] }
        return DocumentValueType.choices(for: kind).map { type in
            TypeChoice(id: type, isPossible: type.converted(value, kind: kind) != nil)
        }
    }

    func type(at path: [Int]) -> DocumentValueType? {
        document.value(at: path).map { DocumentValueType(of: $0, kind: kind) }
    }

    @discardableResult
    func setType(_ type: DocumentValueType, at path: [Int]) -> String? {
        guard canChange(path), let value = document.value(at: path) else { return ReadOnlyText.reason }
        guard let new = type.converted(value, kind: kind) else {
            return Self.refusal(of: Self.line(value), type: type, kind: kind)
        }
        if !new.isStored(like: value) { change(L("Change Type"), at: path) { _ in new } }
        return nil
    }

    /// Called when the input of a row has closed.
    func inputEnded(_ end: CellInputPopover.End) {
        guard let ended = input else { return }
        input = nil
        if ended.part == .name, added == ended.path {
            added = nil
            // The field is there for its name to be asked for.
            if end == .cancelled { undo() } else if end != .left { open(ended.path) }
            return
        }
        guard ended.part == .value, end == .next || end == .previous else { return }
        openNext(after: ended.path, by: end == .next ? 1 : -1)
    }

    /// Tab goes on to the next value that has an input.
    private func openNext(after path: [Int], by step: Int) {
        guard var index = rows.firstIndex(where: { $0.id == path }) else { return }
        while rows.indices.contains(index + step) {
            index += step
            let next = rows[index].id
            guard canChange(next), let value = document.value(at: next), rows[index].isOpen == nil,
                  Self.isShort(value, DocumentValueType(of: value, kind: kind))
            else { continue }
            selection = next
            open(next)
            return
        }
    }

    // MARK: Fields

    func name(at path: [Int]) -> String {
        guard let index = path.last else { return "" }
        guard case .object(let fields)? = document.value(at: Array(path.dropLast())), fields.indices.contains(index)
        else { return String(index) }
        return fields[index].0
    }

    /// Asks for another name.
    func askForName(_ path: [Int]) {
        guard input == nil, openValue == nil, canRename(path) else { return }
        input = RowInput(path: path, part: .name, model: CellInputModel(
            column: L("Name of the Field"), input: .text, opened: name(at: path), takesNull: false
        ) { [weak self] answer in
            guard case .text(let name) = answer else { return nil }
            return self?.rename(path, to: name)
        })
    }

    /// Returns why the field keeps its name.
    func rename(_ path: [Int], to name: String) -> String? {
        let parent = Array(path.dropLast())
        guard canRename(path), let index = path.last, case .object(let fields)? = document.value(at: parent) else {
            return ReadOnlyText.reason
        }
        if name.isEmpty { return L("Give the field a name.") }
        if name.utf8.contains(0) { return ExtendedJSONError.nullCharacter.localizedDescription }
        let isTaken = fields.indices.contains { $0 != index && fields[$0].0.utf8.elementsEqual(name.utf8) }
        if isTaken { return L("There is already a field “\(name)” here.") }
        change(L("Rename Field"), at: parent) { value in
            guard case .object(var fields) = value else { return value }
            fields[index].0 = name
            return .object(fields)
        }
        return nil
    }

    func remove(_ path: [Int]) {
        guard input == nil, openValue == nil, canChange(path), let index = path.last else { return }
        let parent = Array(path.dropLast())
        let left = Self.count(document.value(at: parent)) - 1
        let next = left > 0 ? parent + [min(index, left - 1)] : parent
        var open: [[Int]: Int] = [:]
        for (key, shown) in version.open {
            if let moved = Self.path(key, afterRemoving: path) { open[moved] = shown }
        }
        let past = Set(version.shownPast.compactMap { Self.path($0, afterRemoving: path) })
        change(L("Remove Field"), at: path, open: open, shownPast: past, selection: next) { _ in nil }
        // The one before an added item can be among those that are not shown.
        if !rows.contains(where: { $0.id == next }) { selection = parent.isEmpty ? nil : parent }
    }

    /// Where the value at `path` is once the one at `removed` is gone and
    /// those after it have moved up. Nil when it went as well.
    private static func path(_ path: [Int], afterRemoving removed: [Int]) -> [Int]? {
        let depth = removed.count - 1
        guard path.count > depth, path.prefix(depth) == removed.prefix(depth) else { return path }
        guard path[depth] != removed[depth] else { return nil }
        var moved = path
        if moved[depth] > removed[depth] { moved[depth] -= 1 }
        return moved
    }

    /// Where a new field goes: into the chosen object or list, else beside
    /// the chosen value.
    private var placeOfNewField: [Int] {
        var root: [Int] = []
        if let name = DocumentEdit.fieldsPart(of: kind), case .object(let parts) = document {
            root = parts.firstIndex { $0.0 == name }.map { [$0] } ?? []
        }
        guard let selection, lock(at: selection) == nil else { return root }
        switch document.value(at: selection) {
        case .object?, .array?: return selection
        default: return selection.count > 1 ? Array(selection.dropLast()) : root
        }
    }

    /// Adds a value of `type` and asks for its name, or in a list for the
    /// value.
    func add(_ type: DocumentValueType) {
        guard canWrite, input == nil, openValue == nil else { return }
        let place = placeOfNewField, new = type.newValue(for: kind)
        guard let container = document.value(at: place) else { return }
        switch container {
        case .object, .array: break
        default:
            message = DocumentEdit.Problem.fieldsNotAnObject(name(at: place)).localizedDescription
            return
        }
        let size = Self.count(container), path = place + [size]
        // The input opens at the row, so nothing around it can be closed.
        var nowOpen = version.open, past = version.shownPast
        for depth in 0...place.count {
            let around = Array(place.prefix(depth))
            if nowOpen[around] == nil { nowOpen[around] = Self.childrenShown }
        }
        if size >= nowOpen[place] ?? 0 { past.insert(path) }
        change(L("Add Field"), at: place, open: nowOpen, shownPast: past, selection: path) { value in
            switch value {
            case .object(let fields): return .object(fields + [(Self.unusedName(in: fields), new)])
            case .array(let items): return .array(items + [new])
            default: return value
            }
        }
        if case .object = container {
            added = path
            askForName(path)
        } else {
            self.open(path)
        }
    }

    private static func unusedName(in fields: [(String, BerryDocument)]) -> String {
        let names = Set(fields.map(\.0))
        var name = "field", number = 1
        while names.contains(name) {
            number += 1
            name = "field\(number)"
        }
        return name
    }

    // MARK: One value as text

    /// A value that is shown as a whole below the tree.
    struct OpenValue {
        let path: [Int]
        let name: String
        let type: String
        /// Whether the text is JSON and not the value itself.
        let isJSON: Bool
        let isReadOnly: Bool
        let opened: String
        var text: String {
            didSet {
                guard text != oldValue else { return }
                problem = nil
                hasChanges = text != opened
            }
        }
        var problem: TextProblem?
        private(set) var hasChanges = false
    }

    /// Why a text cannot be read, and where.
    struct TextProblem: Equatable {
        let message: String
        let mark: ErrorMark?
    }

    var openValue: OpenValue?
    /// Counts the texts that were refused. The caret goes to the place each
    /// time.
    private(set) var refusals = 0

    func openAsText(_ path: [Int]) {
        guard input == nil, openValue == nil, let value = document.value(at: path) else { return }
        var text = "", isJSON = false
        if case .string(let string) = value {
            text = string
        } else {
            text = pointID(value, at: path)?.text ?? DocumentCellViewerSheet.text(ofValue: value, kind: kind)
            isJSON = true
        }
        openValue = OpenValue(
            path: path, name: name(at: path), type: DocumentValueType.title(of: value, kind: kind), isJSON: isJSON,
            isReadOnly: !canChange(path), opened: text, text: text
        )
    }

    /// `value`, which is at `path`, as it is copied.
    func copiedText(of value: BerryDocument, at path: [Int]) -> String {
        if let id = pointID(value, at: path) { return id.text }
        switch value {
        case .object, .array: return DocumentCellViewerSheet.text(ofValue: value, kind: kind)
        default: return DocumentValueType.text(of: value)
        }
    }

    func closeValue() { openValue = nil }

    /// Takes the text of the open value. False when it is none of its type,
    /// which the value then says.
    @discardableResult
    func takeValue() -> Bool {
        guard let open = openValue else { return true }
        guard open.hasChanges, canChange(open.path), let old = document.value(at: open.path) else {
            openValue = nil
            return true
        }
        if isPointID(open.path) {
            if let refusal = enter(open.text, at: open.path) {
                openValue?.problem = TextProblem(message: refusal, mark: nil)
                return false
            }
            openValue = nil
            return true
        }
        let new: BerryDocument
        if case .string = old {
            new = .string(open.text)
        } else {
            do {
                new = try read(open.text)
            } catch {
                openValue?.problem = problem(error, in: open.text)
                return false
            }
            guard DocumentValueType.title(of: new, kind: kind) == open.type else {
                let refusal = L("This is no value of the type \(open.type). To change the type, close this text and choose another one.")
                openValue?.problem = TextProblem(message: refusal, mark: nil)
                return false
            }
        }
        openValue = nil
        if !new.isStored(like: old) { change(L("Edit Value"), at: open.path) { _ in new } }
        return true
    }

    private func problem(_ error: any Error, in text: String) -> TextProblem {
        refusals += 1
        let input: ExtendedJSON.Input = kind == .document ? .document : .plainJSON
        let message = error.localizedDescription
        let mark = ExtendedJSON.offset(of: error, in: text, as: input).flatMap { ErrorMark(at: $0, in: text, message: message) }
        return TextProblem(message: message, mark: mark)
    }

    // MARK: The document as text

    var text = "" {
        didSet {
            guard text != oldValue else { return }
            textProblem = nil
            isTextEdited = text != shownText
        }
    }
    private(set) var textProblem: TextProblem?
    /// The text of the version that is shown.
    private var shownText = ""
    /// Compared once for each edit: the text can hold megabytes.
    private var isTextEdited = false

    func show(_ mode: Mode) {
        guard mode != self.mode, input == nil, takeValue() else { return }
        switch mode {
        case .text: takeText()
        case .fields: guard readText() else { return }
        }
        self.mode = mode
        message = nil
    }

    private func takeText() {
        shownText = DocumentCellViewerSheet.text(of: document, kind: kind)
        text = shownText
        textProblem = nil
        isTextEdited = false
    }

    /// Takes the typed text as the next version. False when it cannot be
    /// read, which `textProblem` says.
    private func readText() -> Bool {
        guard isTextEdited else { return true }
        do {
            let new = try DocumentCellViewerSheet.parse(text, kind: kind, replacing: document)
            if !DocumentDifference(from: document, to: new, kind: kind).isEmpty {
                let fresh = Self.version(of: new, isNew: isNew, kind: kind, revision: 0)
                take(L("Edit Text"), fresh.document, size: Self.countAll(new), open: fresh.open, selection: nil)
            }
            shownText = text
            isTextEdited = false
            return true
        } catch {
            textProblem = problem(error, in: text)
            return false
        }
    }

    // MARK: Review

    /// What was changed, the request that does it, and what the connection
    /// asks before it.
    struct Review {
        let edit: DocumentEdit
        let lines: [ReviewLine]
        let command: String
        /// The document the edit was made on; nil for a new one.
        fileprivate let base: BerryDocument?
        /// Whether `base` is a version that the edit was compared with.
        fileprivate let wasCompared: Bool
        fileprivate(set) var level: DangerLevel
    }

    /// One changed field as the review shows it.
    struct ReviewLine {
        enum Kind { case added, removed, changed }

        struct Value {
            let text: String
            let type: String
        }

        let kind: Kind
        let name: String
        let old: Value?
        let new: Value?

        /// `isNewPoint` when the path starts at the point and not at its
        /// payload.
        init(_ change: DocumentChange, kind: DataSourceKind, isNewPoint: Bool = false) {
            if change.old == nil {
                self.kind = .added
            } else {
                self.kind = change.new == nil ? .removed : .changed
            }
            name = change.path.isEmpty ? L("The whole document") : change.name
            let versions = [change.old, change.new]
            let texts: [String?] = if change.old == nil || change.new == nil {
                versions.map { version in version.map { DocumentEditor.preview($0) } }
            } else {
                DocumentEditor.compared(versions, kind: kind, room: DocumentEditor.longestText, lead: 30)
            }
            func value(_ text: String?, _ document: BerryDocument?) -> Value? {
                guard let text, let document else { return nil }
                return Value(text: text, type: DocumentValueType.title(of: document, kind: kind))
            }
            old = value(texts[0], change.old)
            let id = isNewPoint && change.path == ["id"] ? change.new.flatMap { PointID($0) } : nil
            new = value(id?.text ?? texts[1], change.new)
        }
    }

    /// Versions of one value, each in one line. Long ones start `lead`
    /// characters before the place where they differ, which can be past the
    /// `room` that a line has.
    nonisolated static func compared(
        _ values: [BerryDocument?], kind: DataSourceKind, room: Int, lead: Int
    ) -> [String?] {
        let texts = values.map { value in value.map { written($0, kind: kind) } }
        let excerpts: [BinaryExcerpt?] = values.map { value in value.flatMap { BinaryExcerpt($0) } }
        let files = excerpts.compactMap { $0 }
        // The first bytes name the format of a file, which two files can
        // share, and `written` holds no more than the start of a large one.
        // Beside two files there is at most one other value, such as a null.
        if files.count > 1 {
            let isLong = files.contains { 2 * $0.bytes.count > room }
            let shown = fromDifference(excerpts, common: { BinaryExcerpt.commonCount($0) }) { file, place in
                file.text(from: isLong ? max(place - lead / 2, 0) : 0, room: room)
            }
            return zip(shown, texts).map { file, text -> String? in
                file ?? text.map { line(.string($0)) }
            }
        }
        func common(_ texts: [String]) -> Int {
            guard let first = texts.first, texts.contains(where: { $0 != first }) else { return 0 }
            return texts.dropFirst().reduce(first) { $0.commonPrefix(with: $1, options: .literal) }.count
        }
        let isLong = texts.contains { text in (text?.utf8.count ?? 0) > room }
        return fromDifference(texts, common: common) { text, place in
            guard isLong, place > lead else { return line(.string(text)) }
            return "…" + line(.string(String(text.dropFirst(place - lead))))
        }
    }

    /// Each of `values` as `shown` writes it from the place on that `common`
    /// finds, up to which they are alike.
    nonisolated private static func fromDifference<Value: Equatable>(
        _ values: [Value?], common: ([Value]) -> Int, shown: (Value, Int) -> String
    ) -> [String?] {
        let place = common(values.compactMap { $0 })
        var lines = values.map { value in value.map { shown($0, place) } }
        // One that leaves the others later still has to look different.
        for index in values.indices {
            guard let value = values[index] else { continue }
            let twin = values.indices.first { $0 < index && lines[$0] == lines[index] && values[$0] != value }
            if let twin, let other = values[twin] { lines[index] = shown(value, common([other, value])) }
        }
        return lines
    }

    /// `value` as a whole. The fields of plain JSON stand in one order, so
    /// that two versions differ only where their values do. Of a file no more
    /// is written than the sheet shows of any value.
    nonisolated static func written(_ value: BerryDocument, kind: DataSourceKind) -> String {
        if let file = BinaryExcerpt(value) { return file.text(room: ReviewedStatementText.longest) }
        switch value {
        case .object, .array, .vector: break
        default: return value.gridCellString
        }
        guard kind != .document else { return ExtendedJSON.text(value) }
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]
        let data = try? JSONSerialization.data(withJSONObject: value.jsonObject, options: options)
        return data.map { String(decoding: $0, as: UTF8.self) } ?? value.gridCellString
    }

    /// A small object or list is shown as it is written.
    nonisolated private static func preview(_ value: BerryDocument) -> String {
        switch value {
        case .object, .array:
            guard countAll(value) <= 50 else { return line(value) }
            return line(.string(ExtendedJSON.text(value)))
        default: return line(value)
        }
    }

    private(set) var review: Review?
    /// The name typed to confirm, when the connection asks for one.
    var typedName = ""
    private(set) var isSaving = false

    /// Shows what a save would send. With nothing changed there is nothing
    /// to save, and the sheet can close.
    func startReview(on session: DataSourceSession?) {
        guard canWrite, !isSaving, !isComparing, !isDeleted, input == nil, takeValue(), mode == .fields || readText()
        else { return }
        guard let session else {
            message = L("No connection")
            return
        }
        message = nil
        do {
            guard let edit = try collection.edit(document, of: opened, routing: routing) else {
                isFinished = true
                return
            }
            // Edited further after it was compared: what was chosen still
            // holds for the other fields.
            if let conflict {
                isComparing = true
                isReading = true
                comparing = Task { await compare(with: conflict.comparison.server, readAt: conflict.readAt) }
                return
            }
            showReview(of: edit, on: opened, wasCompared: false, session)
        } catch {
            message = error.localizedDescription
        }
    }

    private func showReview(of edit: DocumentEdit, on base: BerryDocument?, wasCompared: Bool, _ session: DataSourceSession) {
        typedName = ""
        let changes = edit.changes + edit.vectors
        let lines = changes.map { ReviewLine($0, kind: kind, isNewPoint: isNew && kind == .vector) }
        review = Review(
            edit: edit, lines: lines, command: DataSourceCommandPreview.render(edit.command, kind: kind),
            base: base, wasCompared: wasCompared, level: DataSourceWriteGate.question(for: edit.command, on: session)
        )
    }

    /// Back to where the review was asked for: the document, or the choices.
    func endReview() {
        guard !isSaving else { return }
        review = nil
        message = nil
    }

    var canSave: Bool {
        guard canWrite, !isSaving, !isDeleted, let review else { return false }
        return review.level.expectedName.map { $0 == typedName } ?? true
    }

    /// Runs the changes with the answers a prompter gives.
    typealias Write = ([DataSourceChangeSet], (any WritePrompter)?) async -> DataSourceBatchOutcome

    func save(on session: DataSourceSession?, write: Write) async {
        guard canSave, let session, let review else { return }
        isSaving = true
        message = nil
        var answer: any WritePrompter = ReviewAnswer(level: review.level, typedName: typedName)
        // macOS can wait long for the owner, and no write of Qdrant asks for
        // the old values.
        if kind == .vector, session.protection.asksForOwner {
            answer = ComparingPrompter(prompter: answer, note: nil) { [collection] in
                await collection.isAsFound(review.edit, of: review.base, wasCompared: review.wasCompared)
            }
        }
        let result = await collection.save(
            review.edit, of: review.base, wasCompared: review.wasCompared, asksOwner: session.protection.asksForOwner
        ) { [answer] in
            await write($0, answer)
        }
        defer { isSaving = false }
        switch result {
        case .saved: isFinished = true
        case .refused(let reason):
            // The gate takes the answer to no other question than the one
            // that was shown, and that can have changed.
            let level = DataSourceWriteGate.question(for: review.edit.command, on: session)
            message = level == review.level ? reason : L("This connection asks for something else now, so nothing was saved. Read what it asks and save again.")
            self.review?.level = level
        case .changedMeanwhile(let server):
            await compare(with: server, readAt: Date())
            guard conflict?.hasOnlyOwnChanges == true else {
                // With a field to choose, that one says it.
                if review.wasCompared, let base = review.base, conflict?.openCount == 0 {
                    message = Self.reasonToCompareAgain(review.edit.changesToReplaced(from: base, to: server, kind: kind))
                }
                return
            }
            showReviewOfChoices(on: session)
            if self.review != nil {
                message = L("The server has the fields of this document in another order now, so nothing was saved. Look at the request once more and save again.")
            }
        case .deletedMeanwhile: isDeleted = true
        }
    }

    /// Why a save of the choices stopped while each of them still holds:
    /// `changes` were made on the server beside an edit, in a value that is
    /// replaced as a whole. Without this the same choices come back and
    /// nothing tells why.
    private static func reasonToCompareAgain(_ changes: [DocumentChange]) -> String {
        guard !changes.isEmpty else {
            return L("The document on the server is no longer as it was compared, so this save was stopped. Your choices stay. Review and save again.")
        }
        var names = changes.prefix(3).map(\.name).joined(separator: ", ")
        if changes.count > 3 { names += ", …" }
        return L("Changed on the server once more: \(names). Your save would replace this as well, so it was stopped. Your choices stay. Review and save again.")
    }

    // MARK: Another version on the server

    /// The versions and what was chosen between them. It stays until
    /// the document is saved, also while it is edited further.
    var conflict: DocumentConflict?
    /// Whether the versions are shown and not the document.
    private(set) var isComparing = false
    /// Whether the server is asked or the versions are being compared.
    private(set) var isReading = false
    /// How far the choices are, once there is a comparison to say it of. A
    /// message comes first, and the sheet says that one.
    var progressToSay: String? {
        guard isComparing, !isReading, review == nil, message == nil else { return nil }
        return conflict?.progress
    }
    /// Makes the comparison that `startReview` asked for.
    @ObservationIgnored private(set) var comparing: Task<Void, Never>?
    /// Asks whether the edits may go, when the server's value was chosen for
    /// each of them.
    var asksToDiscard = false
    /// Whether the document is gone. A save does not make it again, since
    /// there was a reason to delete it.
    private(set) var isDeleted = false
    /// What a deleted document of Elasticsearch was saved with.
    @ObservationIgnored private var routing: String?

    private func compare(with server: BerryDocument, readAt: Date) async {
        guard let opened else { return }
        let mine = document, store = kind, earlier = conflict?.comparison
        review = nil
        message = nil
        isComparing = true
        isReading = true
        conflict = await Task.detached {
            DocumentConflict(opened: opened, server: server, mine: mine, kind: store, readAt: readAt, earlier: earlier)
        }.value
        isReading = false
    }

    /// Reads the version on the server once more, for a comparison that was
    /// open for a while.
    func readAgain() async {
        guard !isSaving, !isReading, isComparing, conflict != nil, let opened else { return }
        isReading = true
        message = nil
        let found = await collection.current(opened)
        isReading = false
        switch found {
        case .changedMeanwhile(let server): await compare(with: server, readAt: Date())
        case .deletedMeanwhile: isDeleted = true
        case .refused(let reason): message = reason
        case .saved: break
        }
    }

    /// Goes back to the edited document, which still belongs to the version
    /// that was opened.
    func keepEditing() {
        guard !isSaving, !isReading else { return }
        isComparing = false
        review = nil
        message = nil
    }

    /// Shows what a save of the choices would send.
    func reviewChoices(on session: DataSourceSession?) {
        guard canWrite, !isSaving, !isReading, conflict?.openCount == 0 else { return }
        guard let session else {
            message = L("No connection")
            return
        }
        showReviewOfChoices(on: session)
    }

    private func showReviewOfChoices(on session: DataSourceSession) {
        guard let conflict else { return }
        let comparison = conflict.comparison
        message = nil
        guard let merged = comparison.merged() else {
            message = L("The choices do not fit together, because a field that holds one of them is no longer there. Choose the server’s value for that field, or keep editing.")
            return
        }
        do {
            guard let edit = try collection.edit(merged, of: comparison.server) else {
                if conflict.dropsEdits { asksToDiscard = true } else { takeServer() }
                return
            }
            showReview(of: edit, on: comparison.server, wasCompared: true, session)
        } catch {
            message = error.localizedDescription
        }
    }

    /// Shows the document as it is on the server, without the edits.
    func takeServer() {
        guard !isSaving, !isReading, let conflict else { return }
        startOver(from: conflict.comparison.server)
    }

    /// Makes the sheet the one of a new document, with the edited version and
    /// the id of the deleted one, and shows what an insert would send.
    func insertAsNew(on session: DataSourceSession?) {
        guard isDeleted, canWrite, let opened else { return }
        if kind == .search { routing = ElasticsearchDocumentID(opened)?.routing }
        let new = Self.asNew(document, kind: kind)
        self.opened = nil
        isDeleted = false
        isComparing = false
        conflict = nil
        review = nil
        history = UndoHistory()
        lastRevision += 1
        version = Self.version(of: new, isNew: true, kind: kind, revision: lastRevision)
        if mode == .text { takeText() }
        startReview(on: session)
    }

    /// A document in the form in which a new one is written: without what the
    /// server adds, and in Elasticsearch with the fields beside the `_id`.
    private static func asNew(_ document: BerryDocument, kind: DataSourceKind) -> BerryDocument {
        switch kind {
        case .document: return document
        case .search:
            guard case .object(let fields) = DocumentEdit.fields(of: document, kind: kind) else { return document }
            return .object([("_id", document["_id"] ?? .null)] + fields)
        case .vector:
            guard case .object(let parts) = document else { return document }
            return .object(parts.filter { ["id", "vector", "payload"].contains($0.0) })
        }
    }

    /// The versions before belong to another document on the server: going
    /// back to one would undo what was changed there.
    private func startOver(from stored: BerryDocument) {
        opened = stored
        conflict = nil
        isComparing = false
        review = nil
        message = nil
        history = UndoHistory()
        lastRevision += 1
        openedRevision = lastRevision
        version = Self.version(of: stored, isNew: false, kind: kind, revision: lastRevision)
        if mode == .text { takeText() }
    }
}
