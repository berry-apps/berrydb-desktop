import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// A document that changed on the server while it was edited, as the screen
/// shows it: the fields that differ, what is chosen for each, and which one
/// the keyboard is at.
///
/// It is made off the main actor, with all of its texts: a list can hold
/// thousands of items to compare.
struct DocumentConflict: Sendable {
    typealias Key = DocumentComparison.Key
    typealias Field = DocumentComparison.Choices.Field
    typealias Option = DocumentComparison.Choices.Option

    /// One field that differs between two of the versions.
    struct Row: Identifiable, Sendable {
        let id: Key
        fileprivate let index: Int
        let name: String
        /// What the field was called before it was renamed here.
        let oldName: String?
        /// The values, or for long ones the part where they differ.
        let texts: Texts
        /// Nil when `texts` leaves nothing out.
        let whole: Texts?
        /// What a choice does that the values do not show.
        let note: String?
    }

    /// Nil where a version does not have the field.
    struct Texts: Equatable, Sendable {
        let opened, server, mine: String?

        func value(of option: Option) -> String? {
            option == .mine ? mine : server
        }
    }

    private(set) var comparison: DocumentComparison
    /// When the version on the server was read.
    let readAt: Date
    /// The fields that both sides changed, those that wait for a choice
    /// first. They keep their places while choices are made.
    let decisions: [Row]
    /// The fields that go together without a question.
    let others: [Row]
    /// More of them than this are folded up.
    static let mostOthers = 10
    private(set) var showsOthers: Bool
    /// The field that the keys act on.
    private(set) var selection: Key?
    private(set) var shownWhole: Set<Key> = []
    /// What the last key or click did, for VoiceOver: its focus stays on the
    /// button while the selection moves. Empty before the first one.
    private(set) var spoken = ""

    /// - Parameter earlier: the comparison before the server was read again or
    ///   the document was edited further. Its choices are kept where they
    ///   still hold.
    init(
        opened: BerryDocument, server: BerryDocument, mine: BerryDocument, kind: DataSourceKind, readAt: Date,
        earlier: DocumentComparison? = nil
    ) {
        var comparison = DocumentComparison(opened: opened, server: server, mine: mine, kind: kind)
        if let earlier { comparison.keepChoices(of: earlier) }
        self.comparison = comparison
        self.readAt = readAt
        var open: [Row] = [], chosen: [Row] = [], others: [Row] = []
        for (index, field) in comparison.choices.fields.enumerated() {
            let row = Self.row(of: field, at: index, kind: kind)
            if field.isOpen {
                open.append(row)
            } else if !field.options.isEmpty, field.state == .both || field.versions.mustBeChosen {
                chosen.append(row)
            } else {
                others.append(row)
            }
        }
        decisions = open + chosen
        self.others = others
        showsOthers = others.count <= Self.mostOthers
        selection = decisions.first?.id ?? others.first?.id
    }

    // MARK: Choices

    func field(of row: Row) -> Field { comparison.choices.fields[row.index] }

    var openCount: Int { comparison.choices.openCount }

    /// Whether an edit made here would not be saved.
    var dropsEdits: Bool { comparison.choices.fields.contains { $0.choice == .server } }

    /// Whether none of the edits made here would be saved.
    var takesOnlyServer: Bool {
        openCount == 0 && dropsEdits && comparison.choices.fields.allSatisfy { $0.choice == nil || $0.choice == .server }
    }

    /// Whether the server changed no field, but only the order in which it
    /// has them. There is nothing to decide then.
    var hasOnlyOwnChanges: Bool {
        comparison.choices.fields.allSatisfy { $0.state == .onlyMine && !$0.isOpen }
    }

    mutating func choose(_ option: Option, for key: Key) {
        comparison.choices.choose(option, for: key)
        selection = key
        sayChoice(of: key)
    }

    mutating func chooseAll(_ option: Option) {
        comparison.choices.chooseAll(option)
        spoken = progress
    }

    /// How far the choices are.
    var progress: String {
        if openCount > 0 { return L("Fields still to choose: \(openCount)") }
        return decisions.isEmpty ? L("Nothing to choose: the changes go together.") : L("Everything is chosen.")
    }

    /// The choice, how many are left, and the field that the next key acts on.
    private mutating func sayChoice(of key: Key) {
        guard let row = (decisions + others).first(where: { $0.id == key }) else { return }
        let chosen = self.field(of: row)
        var parts: [String] = []
        if let choice = chosen.choice { parts.append("\(row.name): \(Self.title(of: choice, for: chosen))") }
        parts.append(progress)
        if selection != key, let next = shownRows.first(where: { $0.id == selection }) { parts.append(next.name) }
        spoken = parts.joined(separator: "\n")
    }

    // MARK: Keyboard

    private var shownRows: [Row] { showsOthers ? decisions + others : decisions }

    /// Goes to the field `step` places further on. Past the last one the
    /// folded fields open.
    mutating func move(by step: Int) {
        let index = shownRows.firstIndex { $0.id == selection }
        if step > 0, index == shownRows.count - 1 || shownRows.isEmpty { showsOthers = true }
        let rows = shownRows
        guard !rows.isEmpty else { return }
        let next = index.map { $0 + step } ?? 0
        let row = rows[min(max(next, 0), rows.count - 1)]
        selection = row.id
        spoken = row.name
    }

    /// Takes the option with this number, from 1 on, for the selected field
    /// and goes on to the next one that waits for a choice.
    mutating func choose(number: Int) {
        guard let row = shownRows.first(where: { $0.id == selection }) else { return }
        let options = field(of: row).options
        guard options.indices.contains(number - 1) else { return }
        comparison.choices.choose(options[number - 1], for: row.id)
        let place = decisions.firstIndex { $0.id == row.id } ?? 0
        let following = decisions[place...] + decisions[..<place]
        if let next = following.first(where: { field(of: $0).isOpen }) { selection = next.id }
        sayChoice(of: row.id)
    }

    mutating func showOthers() { showsOthers = true }

    mutating func toggleWhole(_ key: Key) {
        if shownWhole.remove(key) == nil { shownWhole.insert(key) }
        selection = key
    }

    mutating func toggleWholeOfSelection() {
        guard let row = shownRows.first(where: { $0.id == selection }), row.whole != nil else { return }
        toggleWhole(row.id)
    }

    // MARK: Texts

    private static func row(of field: Field, at index: Int, kind: DataSourceKind) -> Row {
        let versions = field.versions
        let values = [versions.opened, versions.server, versions.mine]
        let shown = DocumentEditor.compared(values, kind: kind, room: 120, lead: 30)
        let types = values.map { value -> String? in
            guard let value else { return nil }
            // The same vector comes out of a text as a list.
            if case .vector = value { return DocumentValueType.array.title(for: kind) }
            return DocumentValueType.title(of: value, kind: kind)
        }
        // The number 5 and the text "5" are written alike.
        let isAlike = shown.indices.contains { one in
            shown.indices.contains { shown[$0] == shown[one] && types[$0] != types[one] }
        }
        // Between the text 5 and the number 6 more than the digit is chosen.
        let isOtherType = types[1] != nil && types[2] != nil && types[1] != types[2]
        let showsTypes = isAlike || isOtherType
        func texts(_ lines: [String?]) -> Texts {
            let named = zip(lines, types).map { line, type -> String? in
                guard let line, showsTypes, let type else { return line }
                return "\(line) (\(type))"
            }
            return Texts(opened: named[0], server: named[1], mine: named[2])
        }
        let written = values.map { value in value.map { DocumentEditor.written($0, kind: kind) } }
        let isWhole = zip(written, shown).allSatisfy { $0 == $1 }
        let notes = [note(on: field), noteOnCharacters(of: written)].compactMap { $0 }
        let whole = isWhole ? nil : texts(written.map { text in text.map { ReviewedStatementText($0, showsAll: false).text } })
        return Row(
            id: versions.key, index: index, name: name(of: versions.key), oldName: versions.oldKey.map { name(of: $0) },
            texts: texts(shown), whole: whole, note: notes.isEmpty ? nil : notes.joined(separator: " ")
        )
    }

    /// A `String` is equal to one that writes an accent in another way, and
    /// the server keeps the two apart.
    private static func noteOnCharacters(of texts: [String?]) -> String? {
        let present = texts.compactMap { $0 }
        let isAlike = present.contains { one in
            present.contains { $0 == one && !$0.utf8.elementsEqual(one.utf8) }
        }
        return isAlike ? L("Two of these values look the same, but their characters are stored in different ways, such as a letter and its accent as one character or as two.") : nil
    }

    private static func name(of key: Key) -> String {
        guard key.part == .fields else {
            let name = key.path.first ?? ""
            return DocumentChange(path: name.isEmpty ? ["vector"] : ["vector", name], old: nil, new: nil).name
        }
        return key.path.isEmpty ? L("The whole document") : DocumentChange(path: key.path, old: nil, new: nil).name
    }

    private static func note(on field: Field) -> String? {
        let versions = field.versions
        guard versions.key.part == .fields else { return nil }
        if versions.key.path.isEmpty {
            return L("You changed the order of the fields, or a name is there twice, so the document is chosen as a whole. Your version replaces all of it, with everything that was changed on the server.")
        }
        if versions.mustBeChosen {
            return L("You gave this value another name, but on the server the field with that name holds another value by now. If you remove this field, its value is lost.")
        }
        guard field.state == .both else { return nil }
        let hasParts = [versions.opened, versions.server, versions.mine].contains { value in
            switch value {
            case .object?, .array?: true
            default: false
            }
        }
        // MongoDB and Elasticsearch write an object field by field, so one that
        // is added to it after this comparison stays.
        return hasParts ? L("This field is chosen as a whole. Your version replaces everything in it that is shown here, also what was added or changed on the server.") : nil
    }

    /// What choosing `option` does.
    static func title(of option: Option, for field: Field) -> String {
        let versions = field.versions, isRenamed = versions.oldKey != nil
        switch option {
        case .server where versions.server == nil:
            return versions.opened == nil ? L("Do not add the field") : L("Leave the field removed")
        case .server: return isRenamed ? L("Keep the old name and the server’s value") : L("Keep the server’s value")
        case .mine where versions.mine == nil: return L("Remove the field")
        case .mine: return isRenamed ? L("Save your new name and your value") : L("Save your value")
        case .serverUnderNewName: return L("Save your new name with the server’s value")
        }
    }

    enum Status: Equatable, Sendable { case open, openAgain, chosen, onlyMine, onlyServer, same }

    static func status(of field: Field) -> Status {
        if field.isOpen { return field.changedAgain ? .openAgain : .open }
        switch field.state {
        case .onlyServer: return .onlyServer
        case .same: return .same
        case .onlyMine: return field.versions.mustBeChosen ? .chosen : .onlyMine
        case .both: return .chosen
        }
    }
}
