import BerryDriverKit

/// A document that was edited here and changed on the server since it was
/// opened: which fields differ between the versions, and what to save.
public struct DocumentComparison: Sendable {
    /// Names a field or a vector.
    public struct Key: Hashable, Sendable {
        /// Apart from each other, since a payload can have a field that is
        /// called "vector".
        public enum Part: Sendable { case fields, vectors }

        public let part: Part
        /// As in `DocumentChange` for a field, where the empty path is the
        /// whole document. For a vector its name, which is empty for the one
        /// without a name.
        public let path: [String]

        public static func field(_ path: [String]) -> Key { Key(part: .fields, path: path) }
        public static func vector(_ name: String) -> Key { Key(part: .vectors, path: [name]) }

        // Names by their bytes, as the server tells fields apart. A `String`
        // is equal to one that writes an accent in another way.
        public static func == (one: Key, other: Key) -> Bool {
            one.part == other.part && one.path.count == other.path.count
                && zip(one.path, other.path).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(part)
            for name in path { hasher.combine(Array(name.utf8)) }
        }
    }

    public typealias Choices = VersionChoices<Key, BerryDocument>

    public let opened: BerryDocument
    public let server: BerryDocument
    public let mine: BerryDocument
    public let kind: DataSourceKind
    public var choices: Choices

    /// - Parameter server: the document as the server has it now.
    public init(opened: BerryDocument, server: BerryDocument, mine: BerryDocument, kind: DataSourceKind) {
        self.opened = opened
        self.server = server
        self.mine = mine
        self.kind = kind
        var versions = FieldVersions(opened: opened, server: server, mine: mine, kind: kind).all()
        if kind == .vector { versions += Self.vectorVersions(opened: opened, server: server, mine: mine) }
        choices = Choices(versions) { Self.isSame($1, $2, at: $0, kind: kind) }
    }

    /// Takes over the choices of a comparison with an earlier version of the
    /// server, as far as they still hold.
    public mutating func keepChoices(of earlier: DocumentComparison) {
        let store = kind
        choices.keepChoices(
            of: earlier.choices, serverThen: { earlier.serverValue(at: $0) },
            isSame: { Self.isSame($1, $2, at: $0, kind: store) }
        )
    }

    private func serverValue(at key: Key) -> BerryDocument? {
        switch key.part {
        case .fields: DocumentEdit.fields(of: server, kind: kind).value(at: key.path)
        case .vectors: DocumentEdit.vector(at: ["vector"] + key.path, of: server)
        }
    }

    /// Another order of fields is no other value, unless the whole document
    /// is one choice: that is so because its order was edited.
    private static func isSame(_ one: BerryDocument, _ other: BerryDocument, at key: Key, kind: DataSourceKind) -> Bool {
        if key.part == .vectors { return DocumentEdit.isSameVector(one, other) }
        let difference = DocumentDifference(from: one, to: other, kind: kind)
        return key.path.isEmpty ? difference.isEmpty : difference.changes.isEmpty
    }

    private static func vectorVersions(
        opened: BerryDocument, server: BerryDocument, mine: BerryDocument
    ) -> [Choices.Versions] {
        var changes = DocumentEdit.vectorChanges(from: opened, to: mine)
        // A point can have been read without its vectors. Each one on the
        // server would then look like a new one.
        if opened["vector"] != nil { changes += DocumentEdit.vectorChanges(from: opened, to: server) }
        var seen: Set<Key> = []
        var versions: [Choices.Versions] = []
        for change in changes {
            let path = ["vector", change.path.count > 1 ? change.path[1] : ""]
            let key = Key.vector(path[1])
            guard seen.insert(key).inserted else { continue }
            versions.append(Choices.Versions(
                key: key, opened: DocumentEdit.vector(at: path, of: opened),
                server: DocumentEdit.vector(at: path, of: server), mine: DocumentEdit.vector(at: path, of: mine)
            ))
        }
        return versions
    }

    // MARK: What to save

    /// The version on the server with what was chosen of the edits made here.
    /// Nil while a field waits for a choice.
    public func merged() -> BerryDocument? {
        guard choices.openCount == 0 else { return nil }
        var fields = DocumentEdit.fields(of: server, kind: kind)
        var vectors = BerryDocument.object(DocumentEdit.vectorsByName(of: server))
        var hasFields = false, hasVectors = false
        for field in choices.fields {
            guard let choice = field.choice, choice != .server else { continue }
            let versions = field.versions
            let value = choice == .mine ? versions.mine : versions.server
            if versions.key.part == .vectors {
                guard let changed = Self.putting(value, at: versions.key.path, into: vectors) else { return nil }
                vectors = changed
                hasVectors = true
                continue
            }
            hasFields = true
            if let oldKey = versions.oldKey {
                guard let without = Self.putting(nil, at: oldKey.path, into: fields) else { return nil }
                fields = without
            }
            guard let changed = Self.putting(value, at: versions.key.path, into: fields) else { return nil }
            fields = changed
        }
        guard let part = DocumentEdit.fieldsPart(of: kind) else { return fields }
        var document = server
        if hasFields {
            guard let changed = Self.putting(fields, at: [part], into: document) else { return nil }
            document = changed
        }
        if hasVectors, case .object(let named) = vectors {
            var written: BerryDocument? = named.isEmpty ? nil : vectors
            if named.count == 1, named[0].0.isEmpty { written = named[0].1 }
            guard let changed = Self.putting(written, at: ["vector"], into: document) else { return nil }
            document = changed
        }
        return document
    }

    /// `document` with `value` at `path`, or without that field. A new field
    /// goes to the end, where a server puts it as well.
    private static func putting(_ value: BerryDocument?, at path: [String], into document: BerryDocument) -> BerryDocument? {
        guard let name = path.last else { return value }
        let parentPath = Array(path.dropLast())
        let change = DocumentChange(path: path, old: nil, new: value)
        guard let parent = document.position(of: parentPath),
              let changed = DocumentEdit.applying(change, named: name, to: document.value(at: parent))
        else { return nil }
        return document.changing(at: parent) { _ in changed }
    }
}

/// Finds the fields to choose between, in the parts of three versions that
/// hold the fields.
private struct FieldVersions {
    typealias Key = DocumentComparison.Key
    typealias Versions = DocumentComparison.Choices.Versions

    /// An edited field, and where to choose it.
    private struct Edit {
        let change: DocumentChange
        let key: Key
        var isShortened: Bool { key.path.count < change.path.count }
    }

    private let kind: DataSourceKind
    private let opened, server, mine: BerryDocument
    private let mineDifference: DocumentDifference
    private let serverChanges: [DocumentChange]
    private let serverKeys: Set<Key>

    init(opened: BerryDocument, server: BerryDocument, mine: BerryDocument, kind: DataSourceKind) {
        self.kind = kind
        self.opened = DocumentEdit.fields(of: opened, kind: kind)
        self.server = DocumentEdit.fields(of: server, kind: kind)
        self.mine = DocumentEdit.fields(of: mine, kind: kind)
        mineDifference = DocumentDifference(from: self.opened, to: self.mine, kind: kind)
        serverChanges = DocumentDifference(from: self.opened, to: self.server, kind: kind).changes
        serverKeys = Set(serverChanges.map { Key.field($0.path) })
    }

    func all() -> [Versions] {
        // No path says that fields stand in another order, or which one of
        // two with the same name was edited.
        guard !mineDifference.isReordered else {
            return [Versions(key: .field([]), opened: opened, server: server, mine: mine)]
        }
        let edits = outermost(mineDifference.changes.map { Edit(change: $0, key: .field(place(of: $0.path))) })
        let renames = Renames(edits, server: server, kind: kind)
        let paired = Set(renames.oldKeys.values)
        var versions: [Versions] = []
        for edit in edits where !paired.contains(edit.key) {
            let old = renames.oldKeys[edit.key]
            let read = (old ?? edit.key).path
            versions.append(Versions(
                key: edit.key, oldKey: old, opened: opened.value(at: read), server: server.value(at: read),
                mine: mine.value(at: edit.key.path), mustBeChosen: renames.losing.contains(edit.key)
            ))
        }
        // Items that the server added to a list stand beside the edit of
        // another item. Its list is listed too, as opened here: the edit has
        // a line of its own.
        let covered = Set(edits.map(\.key))
        for change in serverChanges where !isInside(change.path, of: covered, orEqual: true) {
            versions.append(Versions(key: .field(change.path), opened: change.old, server: change.new, mine: change.old))
        }
        return versions
    }

    /// Where to choose an edit made at `path`: there, or at the field around
    /// it that the server replaced or removed, or at the list in which another
    /// item may stand at that position by now.
    private func place(of path: [String]) -> [String] {
        let certain = DocumentEdit.certainPath(path, from: opened, in: server, kind: kind)
        let around = path.indices.first { depth in
            let outer = Array(path.prefix(depth))
            guard serverKeys.contains(.field(outer)) else { return false }
            // The server added or removed other items of a list.
            return !(certain.count > depth && isList(opened.value(at: outer)) && isList(server.value(at: outer)))
        }
        guard let around else {
            guard certain.count < path.count else { return path }
            // An item with its fields in another order is still that item.
            let isSameList = Self.isSame(opened.value(at: certain), server.value(at: certain), kind: kind)
            return isSameList ? path : certain
        }
        return Array(path.prefix(min(around, certain.count)))
    }

    private func isList(_ value: BerryDocument?) -> Bool {
        if case .array? = value { true } else { false }
    }

    private static func isSame(_ one: BerryDocument?, _ other: BerryDocument?, kind: DataSourceKind) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        return DocumentDifference(from: one, to: other, kind: kind).changes.isEmpty
    }

    /// One edit for each place, and none inside of another.
    private func outermost(_ edits: [Edit]) -> [Edit] {
        let keys = Set(edits.map(\.key))
        var seen: Set<Key> = []
        return edits.filter { !isInside($0.key.path, of: keys, orEqual: false) && seen.insert($0.key).inserted }
    }

    private func isInside(_ path: [String], of keys: Set<Key>, orEqual: Bool) -> Bool {
        if orEqual, keys.contains(.field(path)) { return true }
        return path.indices.contains { keys.contains(.field(Array(path.prefix($0)))) }
    }

    // MARK: Renamed fields

    /// A rename looks like one field that was removed and another that was
    /// added beside it with the same value.
    private struct Renames {
        /// The old key for each new one. When more than one field could be
        /// meant, none is: a wrong guess could drop a value.
        private(set) var oldKeys: [Key: Key] = [:]
        /// Removed fields whose value was to go on under a new name that has
        /// another value on the server by now. Leaving that one in place would
        /// drop the removed value without a question.
        private(set) var losing: Set<Key> = []

        /// Beyond so many pairs to compare within one object it was replaced
        /// rather than edited, and each field is chosen on its own.
        private static let mostPairs = 20_000

        init(_ edits: [Edit], server: BerryDocument, kind: DataSourceKind) {
            var removed: [Key: [Edit]] = [:], added: [Key: [Edit]] = [:]
            for edit in edits where !edit.isShortened {
                let parent = Key.field(Array(edit.key.path.dropLast()))
                if edit.change.new == nil { removed[parent, default: []].append(edit) }
                if edit.change.old == nil { added[parent, default: []].append(edit) }
            }
            func isSame(_ one: BerryDocument?, _ other: BerryDocument?) -> Bool {
                FieldVersions.isSame(one, other, kind: kind)
            }
            for (parent, old) in removed {
                guard let new = added[parent] else { continue }
                let taken = new.filter { edit in
                    let held = server.value(at: edit.key.path)
                    return held != nil && !isSame(held, edit.change.new)
                }
                // Each removed field is compared with the added and with the
                // other removed ones.
                guard old.count * (old.count + new.count) <= Self.mostPairs else {
                    // Any of them can be the one whose new name is taken.
                    if !taken.isEmpty { losing.formUnion(old.map(\.key)) }
                    continue
                }
                for edit in old where taken.contains(where: { isSame($0.change.new, edit.change.old) }) {
                    losing.insert(edit.key)
                }
                for edit in old {
                    let twins = new.filter { isSame($0.change.new, edit.change.old) }
                    let isOnlyOne = old.filter { isSame($0.change.old, edit.change.old) }.count == 1
                    guard isOnlyOne, twins.count == 1, server.value(at: twins[0].key.path) == nil else { continue }
                    oldKeys[twins[0].key] = edit.key
                }
            }
        }
    }
}
