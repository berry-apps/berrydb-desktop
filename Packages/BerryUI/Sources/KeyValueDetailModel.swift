import BerryCore
import BerryKeyValueKit
import Foundation
import Observation

/// One key: its value, the time it has left, and what is typed in place of
/// the value. It stays while something typed is not saved, also when another
/// key is shown meanwhile.
@MainActor
@Observable
final class KeyValueDetailModel {
    enum State: Equatable {
        case loading, shown, missing, expired
        /// The time that was read last is over, and the server has not said
        /// whether the key is gone.
        case timeUp
        case failed(String)
    }

    /// How a string is shown and edited.
    enum Form { case json, text }

    /// One member of a collection, in the columns its type has.
    struct Row: Identifiable, Equatable {
        let id: Int
        /// The place in a list, or the ID of a stream entry.
        var place: String?
        var name: KeyValueBytes?
        var value: KeyValueBytes?
        var score: Double?
        var fields: [KeyValueField] = []
    }

    /// The hash field or sorted set member that is being edited.
    struct MemberEdit: Equatable {
        enum Stored: Equatable {
            case value(KeyValueBytes)
            case score(Double)
        }

        let name: KeyValueBytes
        /// What the server held when it was last read; nil once it is gone.
        var stored: Stored?
        var text: String
    }

    /// What is typed for a new member. A set and a list use one of them.
    struct Addition: Equatable {
        var name = ""
        var value = ""
    }

    /// A longer string is not opened: laying it out and comparing it at each
    /// step takes seconds.
    static let maxEditedBytes = 16 << 20

    let key: KeyValueBytes
    /// For the editor, which keeps its caret and its undo steps by document.
    let id = UUID()
    private(set) var state: State = .loading
    private(set) var type: KeyValueType = .none
    /// All members of a collection, or all bytes of a string.
    private(set) var total: Int?
    private(set) var rows: [Row] = []
    /// The string as it was read, or only its start while `hasMore`.
    private(set) var string: KeyValueBytes?
    private(set) var expiresAt: Date?
    /// A write or the next part is under way.
    private(set) var isBusy = false
    /// Why the last write or read did nothing.
    private(set) var message: String?

    private(set) var isJSON = false
    private(set) var form: Form = .text
    private(set) var json = JSONCellText()
    var text = ""
    /// What somebody else stored after the string was read.
    private(set) var conflict: KeyValueBytes?
    var edit: MemberEdit?
    var addition = Addition()

    @ObservationIgnored private var next: String?
    @ObservationIgnored private var names: Set<KeyValueBytes> = []
    @ObservationIgnored private var loads = 0
    @ObservationIgnored private let access: KeyValueAccess
    @ObservationIgnored private let now: () -> Date

    init(key: KeyValueBytes, access: KeyValueAccess, now: @escaping () -> Date = Date.init) {
        self.key = key
        self.access = access
        self.now = now
    }

    // MARK: Reading

    var hasMore: Bool { next != nil }
    /// Whether the whole string can be loaded into the editor.
    var isTooLong: Bool { type == .string && (total ?? 0) > Self.maxEditedBytes }

    func load() async {
        loads += 1
        let load = loads
        if rows.isEmpty, string == nil { state = .loading }
        do {
            let page = try await access.page(key, nil)
            guard load == loads else { return }
            message = nil
            await show(page)
        } catch {
            guard load == loads else { return }
            state = .failed(KeyValueWriteGate.message(for: error))
        }
    }

    private func show(_ page: KeyValuePage) async {
        (rows, names, conflict) = ([], [], nil)
        // What was typed for a member stays when another key took the place
        // of the one it is in.
        if isMemberChanged { edit?.stored = nil } else { edit = nil }
        take(page)
        if case .string(let bytes) = page.value {
            await open(bytes)
        } else {
            string = nil
        }
        state = type == .none ? .missing : .shown
    }

    func loadMore() async {
        guard let next, !isBusy, state == .shown, !isTooLong else { return }
        isBusy = true
        defer { isBusy = false }
        let load = loads
        do {
            let page = try await access.page(key, next)
            guard load == loads else { return }
            guard page.value.type == type else { return await show(page) }
            take(page)
            if case .string(let bytes) = page.value { await open(bytes) }
            message = nil
        } catch {
            guard load == loads else { return }
            message = KeyValueWriteGate.message(for: error)
        }
    }

    private func take(_ page: KeyValuePage) {
        type = page.value.type
        (total, next) = (page.total, page.next)
        expiresAt = page.timeLeft.map { now().addingTimeInterval($0) }
        rows += members(of: page.value)
    }

    /// SCAN and its relatives can answer with a member more than once
    /// (https://redis.io/docs/latest/commands/scan/#scan-guarantees).
    private func members(of value: KeyValueValue) -> [Row] {
        let first = rows.count
        func numbered(_ members: [(KeyValueBytes, Row)]) -> [Row] {
            members.filter { names.insert($0.0).inserted }.enumerated().map { index, member in
                Row(id: first + index, name: member.0, value: member.1.value, score: member.1.score)
            }
        }
        switch value {
        case .none, .string, .other: return []
        case .hash(let fields):
            let sorted = fields.sorted { $0.name < $1.name }
            return numbered(sorted.map { ($0.name, Row(id: 0, value: $0.value)) })
        case .set(let members):
            return numbered(members.sorted(by: <).map { ($0, Row(id: 0)) })
        case .sortedSet(let members):
            return numbered(members.map { ($0.member, Row(id: 0, score: $0.score)) })
        case .list(let items):
            return items.enumerated().map { Row(id: first + $0, place: String(first + $0), value: $1) }
        case .stream(let entries):
            return entries.enumerated().map { Row(id: first + $0, place: $1.id, fields: $1.fields) }
        }
    }

    // MARK: Time left

    /// The time on screen is up. Nothing can be written at once, and the
    /// server is asked whether somebody gave the key more time.
    func timeIsUp() async {
        guard let expiresAt, expiresAt <= now(), state == .shown else { return }
        state = .timeUp
        await readTimeLeft()
    }

    func readTimeLeft() async {
        do {
            let left = try await access.ttl(key)
            if left == nil, try await access.page(key, nil).value == .none { return state = .expired }
            expiresAt = left.map { now().addingTimeInterval($0) }
            (state, message) = (.shown, nil)
        } catch {
            message = KeyValueWriteGate.message(for: error)
        }
    }

    func changeExpiry(_ change: KeyValueChangeSet) async -> Bool {
        guard state == .shown else { return false }
        guard await write(change) else { return false }
        await readTimeLeft()
        return true
    }

    // MARK: Editing a string

    var isEditable: Bool {
        guard state == .shown, type == .string, !hasMore, let string else { return false }
        return string.isText
    }

    private var typed: String { form == .json && json.isOpen ? json.value : text }
    private var isStringChanged: Bool { string?.isText == true && KeyValueBytes(typed) != string }

    private var isMemberChanged: Bool {
        guard let edit else { return false }
        return switch edit.stored {
        case .value(let stored): KeyValueBytes(edit.text) != stored
        case .score(let stored): Double(edit.text) != stored
        case nil: true
        }
    }

    /// Something typed that the server does not hold.
    var isDirty: Bool { isMemberChanged || isStringChanged }

    /// What was typed where its editor is gone with the key, to be copied.
    var orphanedText: String? {
        var texts: [String] = []
        if state != .shown || !hasMembers {
            if isMemberChanged, let edit { texts.append(edit.text) }
            texts += [addition.name, addition.value].filter { !$0.isEmpty }
        }
        if isStringChanged, !isEditable { texts.append(typed) }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    private var hasMembers: Bool {
        switch type {
        case .hash, .list, .set, .sortedSet, .stream: true
        case .string, .none, .other, .unknown: false
        }
    }

    var canSave: Bool {
        isEditable && isStringChanged && !isBusy && conflict == nil && (form == .text || json.isValid)
    }

    /// The write that Save makes, for its command to be shown.
    var savingChange: KeyValueChangeSet? {
        guard isEditable, isStringChanged, let string else { return nil }
        return .stringReplace(key: key, value: KeyValueBytes(typed), expected: string)
    }

    private func open(_ bytes: KeyValueBytes) async {
        string = bytes
        text = bytes.text ?? ""
        let text = text
        let start = text.first { !$0.isWhitespace }
        isJSON = false
        if !hasMore, start == "{" || start == "[" {
            isJSON = await Task.detached { JSONText.problem(in: text) == nil }.value
        }
        await show(isJSON ? .json : .text)
    }

    private func show(_ form: Form) async {
        // The editor changes from one layout to the next without a moment
        // that has none, so it keeps its place.
        let layout = JSONCellText()
        if form == .json { await layout.open(text) }
        (json, self.form) = (layout, form)
    }

    /// What was typed in one form goes on in the other.
    func select(_ form: Form) async {
        guard form != self.form else { return }
        text = typed
        await show(form)
    }

    /// Takes the line breaks and the indentation out of the text, which is
    /// saved as it stands in the editor.
    func makeOneLine() async {
        guard form == .json, let line = await json.staged(compact: true) else { return }
        text = line
        await show(.text)
    }

    func save() async {
        guard canSave, let change = savingChange, case .stringReplace(_, let value, _) = change else { return }
        let form = form
        guard await write(change) else { return }
        total = value.data.count
        // Typing goes on while the server is asked.
        guard KeyValueBytes(typed) == value else { return string = value }
        await open(value)
        await select(form)
    }

    /// Goes on with what the server holds now, either under the typed text,
    /// which Save then writes over it, or in place of it.
    func resolveConflict(keepingTyped: Bool) async {
        guard let conflict else { return }
        (self.conflict, message) = (nil, nil)
        if keepingTyped { string = conflict } else { await open(conflict) }
    }

    /// Lets go of what was typed for a value that is no longer there.
    func discardTyped() async {
        (string, text, json, edit, addition) = (nil, "", JSONCellText(), nil, Addition())
        await load()
    }

    /// Goes back to what the server holds.
    func revert() async {
        guard let string else { return }
        message = nil
        await open(string)
    }

    // MARK: Editing members

    func beginEditing(_ row: Row) {
        guard state == .shown, let name = row.name else { return }
        message = nil
        if let score = row.score {
            edit = MemberEdit(name: name, stored: .score(score), text: Self.text(of: score))
        } else if let value = row.value, let text = value.text {
            edit = MemberEdit(name: name, stored: .value(value), text: text)
        }
    }

    /// 2 and not 2.0, as the server writes it.
    static func text(of score: Double) -> String {
        Int(exactly: score).map { String($0) } ?? String(score)
    }

    var memberChange: KeyValueChangeSet? {
        guard let edit, state == .shown else { return nil }
        switch edit.stored {
        case .value(let stored):
            let value = KeyValueBytes(edit.text)
            return value == stored ? nil : .hashFieldReplace(key: key, field: edit.name, value: value, expected: stored)
        case .score(let stored):
            guard let score = Self.score(edit.text), score != stored else { return nil }
            return .sortedSetScore(key: key, member: edit.name, score: score, expected: stored)
        case nil:
            return nil
        }
    }

    /// Nil for a text that is no number, or one that no score can be.
    static func score(_ text: String) -> Double? {
        guard let score = Double(text.trimmingCharacters(in: .whitespaces)), !score.isNaN else { return nil }
        return score
    }

    func saveMember() async {
        guard let change = memberChange, let saved = edit, await write(change) else { return }
        let stored: MemberEdit.Stored
        if case .score = saved.stored {
            stored = .score(Self.score(saved.text) ?? 0)
        } else {
            stored = .value(KeyValueBytes(saved.text))
        }
        replace(saved.name, with: stored)
        // Typing goes on while the server is asked.
        if edit?.text == saved.text { edit = nil } else { edit?.stored = stored }
    }

    /// Removes a member or element, and shows the rest as it is.
    func remove(_ row: Row) async {
        let change: KeyValueChangeSet
        switch (type, row.name) {
        case (.hash, let name?): change = .hashFieldDelete(key: key, field: name)
        case (.set, let name?): change = .setRemove(key: key, member: name)
        case (.sortedSet, let name?): change = .sortedSetRemove(key: key, member: name)
        case (.list, _):
            guard let index = row.place.flatMap(Int.init), let value = row.value else { return }
            change = .listRemove(key: key, index: index, value: value)
        default: return
        }
        let isRemoved = await write(change)
        if type == .list {
            // The places behind it have moved, and a refused item means that
            // the list is not as shown any more.
            let message = message
            await load()
            self.message = message
        } else if isRemoved, let name = row.name {
            replace(name, with: nil)
        }
    }

    /// Adds a member and reads the value again, since a new one can stand
    /// anywhere.
    func add(_ change: KeyValueChangeSet) async -> Bool {
        guard state == .shown, await write(change) else { return false }
        await load()
        return true
    }

    private func replace(_ name: KeyValueBytes, with stored: MemberEdit.Stored?) {
        guard let index = rows.firstIndex(where: { $0.name == name }) else { return }
        switch stored {
        case .value(let value): rows[index].value = value
        case .score(let score): rows[index].score = score
        case nil:
            rows.remove(at: index)
            total = total.map { max($0 - 1, 0) }
            // The server deletes a collection with its last member.
            if rows.isEmpty, !hasMore { state = .missing }
        }
    }

    // MARK: Writing

    /// Keeps what was typed, and says why, when nothing was written.
    private func write(_ change: KeyValueChangeSet) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            try await access.write(change)
            message = nil
            return true
        } catch {
            message = KeyValueWriteGate.message(for: error)
            if case KeyValueWriteError.valueChanged(let now) = error { await takeChange(now, refusing: change) }
            if case KeyValueWriteError.keyMissing = error { state = .missing }
            return false
        }
    }

    private func takeChange(_ now: KeyValueBytes?, refusing change: KeyValueChangeSet) async {
        switch change {
        case .stringReplace:
            if let now { conflict = now } else { await showWhatReplacedTheString() }
        case .hashFieldReplace(_, let field, _, _):
            let stored = now.map { MemberEdit.Stored.value($0) }
            edit?.stored = stored
            replace(field, with: stored)
        case .sortedSetScore(_, let member, _, _):
            let stored = now?.text.flatMap(Double.init).map { MemberEdit.Stored.score($0) }
            edit?.stored = stored
            replace(member, with: stored)
        default: break
        }
    }

    /// The string is gone, and there can be a key of another type in its
    /// place. The typed text stays, to be copied.
    private func showWhatReplacedTheString() async {
        guard let page = try? await access.page(key, nil) else { return }
        if case .string(let bytes) = page.value, page.next == nil {
            conflict = bytes
        } else {
            take(page)
            state = type == .none ? .missing : .shown
        }
    }
}

extension KeyValueValue {
    var type: KeyValueType {
        switch self {
        case .none: .none
        case .string: .string
        case .hash: .hash
        case .list: .list
        case .set: .set
        case .sortedSet: .sortedSet
        case .stream: .stream
        case .other(let name): .other(name)
        }
    }
}
