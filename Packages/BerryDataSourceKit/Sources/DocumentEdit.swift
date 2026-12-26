import Foundation

/// An edit of one document: what a person reviews, and the write that does
/// just that.
public struct DocumentEdit: Sendable {
    public enum Problem: Error, Equatable {
        case changedID, changedPointID
        /// Elasticsearch takes a text as the `_id` of a new document.
        case unusableID
        /// Qdrant has no way to write the name in a request that removes it.
        case cannotRemove(String)
        /// The part of a hit or a point with this name is no object.
        case fieldsNotAnObject(String)
        /// A change beside that part, which no request could carry.
        case outsideOfFields(String, part: String)
        case repeatedName
        case noVector
        /// The write would replace the number at this place, which nobody
        /// changed, by a rounded one.
        case inexactNumber(String)
    }

    /// Named from the document on, or from its payload or `_source` in the
    /// stores that keep the fields there.
    public let changes: [DocumentChange]
    /// The vectors of a Qdrant point that were changed: `vector`, or one path
    /// with the name for each when the point has named ones.
    public let vectors: [DocumentChange]
    /// Whether the document is written as a whole, see
    /// `DocumentDifference.isReordered`.
    public let isReordered: Bool
    public let command: DataSourceChangeSet
    /// The document as it is read after the write, for a write that decides
    /// all of it.
    public let whole: BerryDocument?

    /// Elasticsearch is asked for a document that is new, since a write under
    /// an `_id` that exists replaces the document there. It keeps one with
    /// `routing` on the shard that belongs to that value.
    public init(
        inserting document: BerryDocument, into collection: String, kind: DataSourceKind, routing: String? = nil
    ) throws {
        try Self.requireInsertable(document, kind: kind)
        var fields: [(String, BerryDocument)] = []
        if case .object(let all) = document { fields = all }
        changes = fields.map { DocumentChange(path: [$0.0], old: nil, new: $0.1) }
        vectors = []
        isReordered = false
        guard kind == .search else {
            whole = document
            command = .insert(collection: collection, document: document)
            return
        }
        let source = ("_source", BerryDocument.object(fields.filter { $0.0 != "_id" }))
        guard case .string(let id)? = document["_id"] else {
            whole = .object([source])
            command = .insert(collection: collection, document: document)
            return
        }
        var parts: [(String, BerryDocument)] = [("_id", .string(id)), source]
        if let routing { parts.append(("_routing", .string(routing))) }
        whole = .object(parts)
        let target = ElasticsearchDocumentID(id: id, routing: routing, condition: .isNew).document
        let written = fields.map { $0.0 == "_id" ? ($0.0, target) : $0 }
        command = .insert(collection: collection, document: .object(written))
    }

    /// Nil when nothing changed. `hasOwnCollation` is what
    /// `DocumentPaging` tells of a collection of MongoDB, and true when it is
    /// not known.
    public init?(
        of opened: BerryDocument, to edited: BerryDocument, in collection: String, kind: DataSourceKind,
        hasOwnCollation: Bool = true
    ) throws {
        let idName = kind == .vector ? "id" : "_id"
        let id = opened[idName] ?? .null
        guard id.isStored(like: edited[idName] ?? .null) else {
            throw kind == .vector ? Problem.changedPointID : .changedID
        }
        if kind != .document, Self.hasRepeatedName(edited) { throw Problem.repeatedName }
        let after = Self.fields(of: edited, kind: kind)
        try Self.requireFields(after, kind: kind)
        try Self.requireSameOthers(opened, edited, kind: kind)
        let difference = DocumentDifference(from: Self.fields(of: opened, kind: kind), to: after, kind: kind)
        vectors = kind == .vector ? try Self.editedVectors(from: opened, to: edited) : []
        guard !difference.isEmpty || !vectors.isEmpty else { return nil }
        changes = difference.changes
        isReordered = difference.isReordered
        // The new order of the fields counts as well.
        whole = difference.isReordered ? edited : nil
        switch kind {
        case .document:
            command = MongoDocumentEdit.command(
                for: difference, from: opened, to: edited, in: collection, hasOwnCollation: hasOwnCollation
            )
        case .search:
            var target = ElasticsearchDocumentID(opened)
            target?.condition = .version(nil)
            let patch = Self.partial(difference.changes[...], in: after)
            try Self.requireExact(patch, opened: Self.fields(of: opened, kind: kind), kind: kind)
            command = .update(collection: collection, id: target?.document ?? id, patch: patch)
        case .vector:
            let payload = try Self.payload(difference.changes, in: after)
            let written = BerryDocument.object(payload)["payload"] ?? .null
            try Self.requireExact(written, opened: Self.fields(of: opened, kind: kind), kind: kind)
            command = .update(collection: collection, id: id, patch: .object(Self.patch(of: vectors) + payload))
        }
    }

    /// The command for the version of the document that was read right before
    /// the write. Elasticsearch then checks as part of the write that it is
    /// still that one; the commands for the other stores are the same for
    /// every version.
    public func command(on stored: BerryDocument) -> DataSourceChangeSet {
        guard case .update(let collection, let id, let patch) = command, var target = ElasticsearchDocumentID(id),
              target.condition == .version(nil), case .version(let version)? = ElasticsearchDocumentID(stored)?.condition
        else { return command }
        target.condition = .version(version)
        return .update(collection: collection, id: target.document, patch: patch)
    }

    // MARK: Fields

    /// The part of a document that holds the fields a person edits. The rest
    /// is what the store adds, such as the score of a search. A part that is
    /// missing or null holds no fields.
    public static func fields(of document: BerryDocument, kind: DataSourceKind) -> BerryDocument {
        guard let part = fieldsPart(of: kind) else { return document }
        let fields = document[part] ?? .null
        return fields == .null ? .object([]) : fields
    }

    /// The name of the part that holds the fields; nil where the document
    /// itself does.
    public static func fieldsPart(of kind: DataSourceKind) -> String? {
        switch kind {
        case .document: nil
        case .search: "_source"
        case .vector: "payload"
        }
    }

    private static func requireFields(_ fields: BerryDocument, kind: DataSourceKind) throws {
        guard let part = fieldsPart(of: kind) else { return }
        guard case .object = fields else { throw Problem.fieldsNotAnObject(part) }
    }

    /// Nothing beside the fields, the id and the vector can be written. A
    /// field that was typed there would be lost while the rest is saved.
    private static func requireSameOthers(_ opened: BerryDocument, _ edited: BerryDocument, kind: DataSourceKind) throws {
        guard let part = fieldsPart(of: kind) else { return }
        let before = others(in: opened, kind: kind), after = others(in: edited, kind: kind)
        guard let change = DocumentDifference(from: before, to: after, kind: kind).changes.first else { return }
        throw Problem.outsideOfFields(change.path.first ?? "", part: part)
    }

    private static func others(in document: BerryDocument, kind: DataSourceKind) -> BerryDocument {
        guard case .object(let parts) = document else { return .object([]) }
        let own: Set<String> = kind == .search ? ["_id", "_source"] : ["id", "payload", "vector"]
        return .object(parts.filter { !own.contains($0.0) })
    }

    /// Refuses a new document of which the request would leave something out.
    private static func requireInsertable(_ document: BerryDocument, kind: DataSourceKind) throws {
        guard kind != .document else { return }
        if hasRepeatedName(document) { throw Problem.repeatedName }
        switch document["_id"] {
        case .string(let id)? where !id.isEmpty: break
        case nil: break
        default: if kind == .search { throw Problem.unusableID }
        }
        guard kind == .vector else { return }
        try requireSameOthers(.object([]), document, kind: kind)
        try requireFields(fields(of: document, kind: kind), kind: kind)
        guard isVector(numbers(in: document["vector"] ?? .null)) else { throw Problem.noVector }
    }

    /// Whether the JSON of `value` would have to hold a name twice. It keeps
    /// one of the two fields and says nothing.
    private static func hasRepeatedName(_ value: BerryDocument) -> Bool {
        switch value {
        case .object(let fields):
            let names = Set(fields.map { $0.0 })
            return names.count < fields.count || fields.contains { hasRepeatedName($0.1) }
        case .array(let items): return items.contains { hasRepeatedName($0) }
        default: return false
        }
    }

    /// A list goes to Elasticsearch as a whole, as does each field of a
    /// payload to Qdrant, with the numbers in it that nobody touched. A whole
    /// number that `Int64` has no room for was read as the nearest `Double`,
    /// so 12345678901234567890 would become 12345678901234567168.
    private static func requireExact(_ sent: BerryDocument, opened: BerryDocument, kind: DataSourceKind) throws {
        var read: Set<Double> = []
        collectLargeNumbers(in: opened, kind: kind, into: &read)
        guard !read.isEmpty, let path = placeOfNumber(in: sent, among: read) else { return }
        throw Problem.inexactNumber(DocumentChange(path: path, old: nil, new: nil).name)
    }

    private static func collectLargeNumbers(
        in value: BerryDocument, kind: DataSourceKind, into numbers: inout Set<Double>
    ) {
        switch value {
        case .double(let number): if canBeRounded(number, kind: kind) { numbers.insert(number) }
        case .array(let items): for item in items { collectLargeNumbers(in: item, kind: kind, into: &numbers) }
        case .object(let fields): for field in fields { collectLargeNumbers(in: field.1, kind: kind, into: &numbers) }
        default: break
        }
    }

    /// Elasticsearch keeps the digits of a number as they were sent, so
    /// 100000000000000000001 can stand behind 1e20. Qdrant keeps whole
    /// numbers up to 2^64 and makes a `Double` of any other number that
    /// `Int64` has no room for
    /// (https://docs.rs/serde_json/1.0.117/serde_json/struct.Number.html), so
    /// those are read as they are stored. The largest whole number is
    /// rounded to 2^64 itself.
    private static func canBeRounded(_ number: Double, kind: DataSourceKind) -> Bool {
        if kind == .vector { return number >= 0x1p63 && number <= 0x1p64 }
        return number.magnitude >= 0x1p63
    }

    /// Where `value` first holds one of `numbers`.
    private static func placeOfNumber(in value: BerryDocument, among numbers: Set<Double>) -> [String]? {
        switch value {
        case .double(let number): return numbers.contains(number) ? [] : nil
        case .array(let items):
            for (index, item) in items.enumerated() {
                if let inner = placeOfNumber(in: item, among: numbers) { return [String(index)] + inner }
            }
        case .object(let fields):
            for (name, field) in fields {
                if let inner = placeOfNumber(in: field, among: numbers) { return [name] + inner }
            }
        default: break
        }
        return nil
    }

    private static func editedVectors(from opened: BerryDocument, to edited: BerryDocument) throws -> [DocumentChange] {
        let changes = vectorChanges(from: opened, to: edited)
        guard changes.isEmpty || isVector(numbers(in: edited["vector"] ?? .null)) else { throw Problem.noVector }
        return changes
    }

    /// Each vector that differs between two versions of a point.
    public static func vectorChanges(from old: BerryDocument, to new: BerryDocument) -> [DocumentChange] {
        let before = vectorsByName(of: old), after = vectorsByName(of: new)
        let areNamed = [old, new].contains { point in
            if case .object? = point["vector"] { true } else { false }
        }
        func change(_ name: String, _ opened: BerryDocument?, _ edited: BerryDocument?) -> DocumentChange {
            DocumentChange(path: areNamed ? ["vector", name] : ["vector"], old: opened, new: edited.map { numbers(in: $0) })
        }
        var changes: [DocumentChange] = []
        for (name, vector) in after {
            let opened = BerryDocument.object(before).field(named: name)
            let isSame = opened.map { DocumentDifference(from: numbers(in: $0), to: numbers(in: vector), kind: .vector).isEmpty }
            if isSame != true { changes.append(change(name, opened, vector)) }
        }
        for (name, vector) in before where BerryDocument.object(after).field(named: name) == nil {
            changes.append(change(name, vector, nil))
        }
        return changes
    }

    /// The vector of a point at the path of one of `vectorChanges`.
    public static func vector(at path: [String], of point: BerryDocument) -> BerryDocument? {
        BerryDocument.object(vectorsByName(of: point)).field(named: path.count > 1 ? path[1] : "")
    }

    /// The vector without a name has the empty one, as on the server, which
    /// gives it back like that beside sparse vectors
    /// (https://qdrant.tech/documentation/manage-data/vectors/).
    static func vectorsByName(of point: BerryDocument) -> [(String, BerryDocument)] {
        switch point["vector"] {
        case nil, .null?: []
        case .object(let named)?: named
        case let vector?: [("", vector)]
        }
    }

    /// Only the vectors that changed. Qdrant keeps the others and refuses the
    /// request for a point that is gone
    /// (https://qdrant.tech/documentation/manage-data/points/#update-vectors,
    /// since 1.2).
    private static func patch(of vectors: [DocumentChange]) -> [(String, BerryDocument)] {
        var named: [(String, BerryDocument)] = []
        var removed: [BerryDocument] = []
        var patch: [(String, BerryDocument)] = []
        for change in vectors {
            if let new = change.new {
                if change.path.count > 1 { named.append((change.path[1], new)) } else { patch.append(("vector", new)) }
            } else if change.path.count > 1 {
                removed.append(.string(change.path[1]))
            }
        }
        if !named.isEmpty { patch.append(("vector", .object(named))) }
        if !removed.isEmpty { patch.append(("removedVectors", .array(removed))) }
        return patch
    }

    /// Vectors as a text gives them back: lists of numbers, under their names
    /// when a point has several.
    private static func numbers(in value: BerryDocument) -> BerryDocument {
        switch value {
        case .vector(let floats): .array(floats.map { .double(Double($0)) })
        case .array(let items): .array(items.map { numbers(in: $0) })
        case .object(let named): .object(named.map { ($0.0, numbers(in: $0.1)) })
        default: value
        }
    }

    /// Whether `value` has one of the forms the driver sends: a list of
    /// numbers, a list of such lists, or an object with named vectors, of
    /// which one can also be sparse
    /// (https://qdrant.tech/documentation/manage-data/vectors/).
    private static func isVector(_ value: BerryDocument) -> Bool {
        if isDense(value) { return true }
        guard case .object(let named) = value, !named.isEmpty else { return false }
        return named.allSatisfy { isDense($0.1) || isSparse($0.1) }
    }

    private static func isDense(_ value: BerryDocument) -> Bool {
        if isNumbers(value) { return true }
        guard case .array(let rows) = value, !rows.isEmpty else { return false }
        return rows.allSatisfy { isNumbers($0) }
    }

    private static func isSparse(_ value: BerryDocument) -> Bool {
        guard case .object(let parts) = value, parts.count == 2,
              case .array(let indices)? = value["indices"], case .array(let values)? = value["values"]
        else { return false }
        let areWhole = indices.allSatisfy { index in
            if case .int(let number) = index { number >= 0 } else { false }
        }
        return areWhole && indices.count == values.count && (values.isEmpty || isNumbers(.array(values)))
    }

    private static func isNumbers(_ value: BerryDocument) -> Bool {
        guard case .array(let items) = value, !items.isEmpty else { return false }
        return items.allSatisfy { item in
            switch item {
            case .int, .double: true
            default: false
            }
        }
    }

    /// What has to happen to one field so that a document holds some changes.
    enum Step {
        case set(BerryDocument), remove
        case inside(ArraySlice<DocumentChange>)
    }

    /// `changes`, which are alike down to `depth`, by the field they are in.
    /// A list counts as one value: not every update can name an item of it.
    static func steps(
        _ changes: ArraySlice<DocumentChange>, in edited: BerryDocument, depth: Int = 0
    ) -> [(name: String, step: Step)] {
        var steps: [(name: String, step: Step)] = []
        var rest = changes
        while let first = rest.first {
            let name = first.path[depth]
            let group = rest.prefix { $0.path[depth].utf8.elementsEqual(name.utf8) }
            rest = rest.dropFirst(group.count)
            guard let value = edited.field(named: name) else {
                steps.append((name, .remove))
                continue
            }
            if case .object = value, first.path.count > depth + 1 {
                steps.append((name, .inside(group)))
            } else {
                steps.append((name, .set(value)))
            }
        }
        return steps
    }

    /// What changed, inside of the documents it is in. A field to remove
    /// holds `removed`.
    private static func partial(
        _ changes: ArraySlice<DocumentChange>, in edited: BerryDocument, depth: Int = 0
    ) -> BerryDocument {
        var fields: [(String, BerryDocument)] = []
        for (name, step) in steps(changes, in: edited, depth: depth) {
            switch step {
            case .set(let value): fields.append((name, value))
            case .inside(let inner):
                fields.append((name, partial(inner, in: edited.field(named: name) ?? .null, depth: depth + 1)))
            case .remove: fields.append((name, removed))
            }
        }
        return .object(fields)
    }

    /// Stands in a patch for Elasticsearch where a field goes. JSON has no
    /// such value, so no field of a document can hold it.
    static let removed = BerryDocument.bson(.undefined)

    /// The request body that makes `patch` of a document. Elasticsearch
    /// merges the documents inside of a partial one with those it has, but
    /// cannot remove a field that way: that takes a script. This one is always
    /// the same, and names and values only go into its parameters
    /// (https://www.elastic.co/guide/en/elasticsearch/reference/current/docs-update.html).
    public static func elasticsearchBody(_ patch: BerryDocument) -> BerryDocument {
        var changes: [(path: [BerryDocument], value: BerryDocument)] = []
        func collect(_ value: BerryDocument, at path: [BerryDocument]) {
            // An empty document is a value of its own.
            guard case .object(let fields) = value, !fields.isEmpty else {
                changes.append((path, value))
                return
            }
            for (name, inner) in fields { collect(inner, at: path + [.string(name)]) }
        }
        collect(patch, at: [])
        guard changes.contains(where: { $0.value == removed }) else { return .object([("doc", patch)]) }
        let steps = changes.map { change -> BerryDocument in
            let path = ("path", BerryDocument.array(change.path))
            return .object(change.value == removed ? [path] : [path, ("value", change.value)])
        }
        return .object([("script", .object([
            ("lang", .string("painless")), ("source", .string(script)), ("params", .object([("changes", .array(steps))])),
        ]))])
    }

    /// Makes the documents on the way to a field when they are not there, as
    /// a partial document does.
    private static let script = """
    for (def change : params.changes) { \
    def at = ctx._source; int last = change.path.size() - 1; \
    for (int i = 0; i < last; i++) { \
    if (!(at[change.path[i]] instanceof Map)) { at[change.path[i]] = new HashMap(); } \
    at = at[change.path[i]]; } \
    if (change.containsKey('value')) { at[change.path[last]] = change.value; } \
    else { at.remove(change.path[last]); } }
    """

    /// Qdrant sets and removes whole fields of a payload and leaves the
    /// others and the vector
    /// (https://qdrant.tech/documentation/concepts/payload/#set-payload).
    private static func payload(_ changes: [DocumentChange], in edited: BerryDocument) throws -> [(String, BerryDocument)] {
        var set: [(String, BerryDocument)] = []
        var removed: [BerryDocument] = []
        for (name, step) in steps(changes[...], in: edited) {
            if case .remove = step {
                guard DocumentFilter.payloadKey(name) != nil else { throw Problem.cannotRemove(name) }
                removed.append(.string(name))
            } else {
                set.append((name, edited.field(named: name) ?? .null))
            }
        }
        var patch: [(String, BerryDocument)] = []
        if !set.isEmpty { patch.append(("payload", .object(set))) }
        if !removed.isEmpty { patch.append(("removedPayload", .array(removed))) }
        return patch
    }

    // MARK: Another version on the server

    /// Whether `stored` already holds these changes, as after an attempt
    /// whose answer was lost.
    public func isApplied(to stored: BerryDocument, kind: DataSourceKind) -> Bool {
        let fields = Self.fields(of: stored, kind: kind)
        if let whole {
            let isSame = DocumentDifference(from: Self.fields(of: whole, kind: kind), to: fields, kind: kind).isEmpty
            return isSame && (kind != .vector || Self.isSameVector(whole["vector"], stored["vector"]))
        }
        let hasVectors = vectors.allSatisfy { Self.isSameVector($0.new, Self.vector(at: $0.path, of: stored)) }
        return hasVectors && changes.allSatisfy { change in
            let current = fields.value(at: change.path)
            guard let new = change.new, let held = current else { return change.new == nil && current == nil }
            return DocumentDifference(from: held, to: new, kind: kind).isEmpty
        }
    }

    /// Whether `stored` holds the same as `opened` wherever this write puts
    /// something else, so that it replaces nothing that was not looked at.
    /// What it leaves alone can have changed.
    public func replacesTheSame(in stored: BerryDocument, as opened: BerryDocument, kind: DataSourceKind) -> Bool {
        let before = Self.fields(of: opened, kind: kind), now = Self.fields(of: stored, kind: kind)
        guard !isReordered else { return DocumentDifference(from: before, to: now, kind: kind).isEmpty }
        let hasSameVectors = vectors.allSatisfy { change in
            Self.isSameVector(Self.vector(at: change.path, of: opened), Self.vector(at: change.path, of: stored))
        }
        guard hasSameVectors else { return false }
        return Self.replacedPaths(changes, in: before, kind: kind).allSatisfy { path in
            // Elasticsearch would put an object in place of a value that
            // stands around the field by now.
            if path.count > 1 {
                guard case .object? = now.value(at: Array(path.dropLast())) else { return false }
            }
            let old = before.value(at: path), current = now.value(at: path)
            guard let old, let current else { return old == nil && current == nil }
            return DocumentDifference(from: old, to: current, kind: kind).changes.isEmpty
        }
    }

    /// The changes between two versions that `stored` would lose to this
    /// write: those made beside an edit, in a value that is replaced as a
    /// whole.
    public func changesToReplaced(
        from opened: BerryDocument, to stored: BerryDocument, kind: DataSourceKind
    ) -> [DocumentChange] {
        let before = Self.fields(of: opened, kind: kind), now = Self.fields(of: stored, kind: kind)
        let paths = Self.replacedPaths(changes, in: before, kind: kind)
        return DocumentDifference(from: before, to: now, kind: kind).changes.filter { change in
            paths.contains { path in
                let depth = min(path.count, change.path.count)
                let one = Array(path.prefix(depth)), other = Array(change.path.prefix(depth))
                return DocumentComparison.Key.field(one) == .field(other)
            }
        }
    }

    /// The values that are replaced for `changes`, each of which has to be as
    /// it was compared. Qdrant replaces whole fields of the payload. MongoDB
    /// and Elasticsearch go into objects. A list is one value there: another
    /// item can stand at the position by now.
    static func replacedPaths(
        _ changes: [DocumentChange], in opened: BerryDocument, kind: DataSourceKind
    ) -> [[String]] {
        let goesInside = switch kind {
        case .document: MongoDocumentEdit.areNamedByPaths(changes)
        case .search: true
        case .vector: false
        }
        var paths: [[String]] = []
        for change in changes {
            let path = goesInside ? upToList(change.path, in: opened) : Array(change.path.prefix(1))
            // All changes in one field follow each other.
            if let last = paths.last, DocumentComparison.Key.field(last) == .field(path) { continue }
            paths.append(path)
        }
        return paths
    }

    private static func upToList(_ path: [String], in opened: BerryDocument) -> [String] {
        let end = path.indices.dropFirst().first { depth in
            if case .object? = opened.value(at: Array(path.prefix(depth))) { false } else { true }
        }
        return Array(path.prefix(end ?? path.count))
    }

    /// Whether two vectors are one as Qdrant keeps it, which is with the
    /// precision of a `Float`.
    static func isSameVector(_ one: BerryDocument?, _ other: BerryDocument?) -> Bool {
        guard let one, let other else { return one == nil && other == nil }
        return DocumentDifference(from: floats(in: one), to: floats(in: other), kind: .vector).isEmpty
    }

    private static func floats(in value: BerryDocument) -> BerryDocument {
        switch value {
        case .int(let number): return .double(Double(Float(number)))
        case .double(let number): return .double(Double(Float(number)))
        case .array(let items): return .array(items.map { floats(in: $0) })
        case .object(let parts):
            // The indices of a sparse vector are no numbers to round.
            let hasIndices = isSparse(numbers(in: value))
            return .object(parts.map { ($0.0, hasIndices && $0.0 == "indices" ? $0.1 : floats(in: $0.1)) })
        case .vector: return numbers(in: value)
        default: return value
        }
    }

    /// `path` as far as it leads to the same place in both versions: up to
    /// the first list whose item may be another one by now, since somebody
    /// put one in front, took one away or changed it.
    static func certainPath(
        _ path: [String], from opened: BerryDocument, in stored: BerryDocument, kind: DataSourceKind
    ) -> [String] {
        var before = opened, now = stored
        for (depth, name) in path.enumerated() {
            if case .array(let old) = before {
                guard case .array(let new) = now, isSameItem(name, of: old, in: new, kind: kind) else {
                    return Array(path.prefix(depth))
                }
            }
            guard let nextBefore = before.value(at: [name]), let nextNow = now.value(at: [name]) else { return path }
            before = nextBefore
            now = nextNow
        }
        return path
    }

    private static func isSameItem(
        _ name: String, of old: [BerryDocument], in new: [BerryDocument], kind: DataSourceKind
    ) -> Bool {
        guard let index = Int(name), old.indices.contains(index), new.indices.contains(index) else { return false }
        let item = old[index]
        func isSame(_ other: BerryDocument) -> Bool { DocumentDifference(from: item, to: other, kind: kind).isEmpty }
        guard isSame(new[index]) else { return false }
        if old.count == new.count { return true }
        // With items added or removed, one of two that are alike can stand
        // where the other was.
        let alike = old.filter { isSame($0) }.count + new.filter { isSame($0) }.count
        return alike == 2
    }

    static func applying(_ change: DocumentChange, named name: String, to parent: BerryDocument?) -> BerryDocument? {
        switch parent {
        case .object(var fields)?:
            let index = fields.firstIndex { $0.0.utf8.elementsEqual(name.utf8) }
            if let index, let new = change.new {
                fields[index].1 = new
            } else if let index {
                fields.remove(at: index)
            } else if let new = change.new {
                fields.append((name, new))
            }
            return .object(fields)
        case .array(var items)?:
            guard let index = Int(name), items.indices.contains(index), let new = change.new else { return nil }
            items[index] = new
            return .array(items)
        default: return nil
        }
    }
}

extension DocumentEdit.Problem: LocalizedError {
    public var errorDescription: String? { message(in: dataSourceKitModuleBundle) }

    func message(in bundle: Bundle) -> String {
        switch self {
        case .changedID:
            String(localized: "The _id of a document cannot change. Put it back, or insert a new document.", bundle: bundle)
        case .changedPointID:
            String(localized: "The id of a point cannot change. Put it back, or insert a new point.", bundle: bundle)
        case .unusableID:
            String(localized: "The _id of a document is a text, such as \"42\". Without one the server makes it.", bundle: bundle)
        case .cannotRemove(let name):
            String(
                localized: "Qdrant cannot remove “\(name)”, because its name holds a quote or a backslash. Keep the field, or give it an empty value.",
                bundle: bundle
            )
        case .fieldsNotAnObject(let part):
            String(
                localized: "“\(part)” holds the fields, so it is an object. Write it like {\"name\": \"value\"}.", bundle: bundle
            )
        case .outsideOfFields(let name, let part):
            String(
                localized: "“\(name)” stands beside \(part), where nothing can change. Put new fields into \(part), and leave the rest as it was.",
                bundle: bundle
            )
        case .repeatedName:
            String(localized: "Two fields have the same name. Rename or remove one of them.", bundle: bundle)
        case .inexactNumber(let name):
            String(
                localized: "“\(name)” holds a number that is too large to be read exactly. This change would write it back rounded, so it cannot be saved. Take it back, and change only fields outside of that list or object.",
                bundle: bundle
            )
        case .noVector:
            String(localized: "The vector of this point is missing or cannot be read. Write a list of numbers, a list of such lists, or an object with the named vectors.", bundle: bundle)
        }
    }
}
