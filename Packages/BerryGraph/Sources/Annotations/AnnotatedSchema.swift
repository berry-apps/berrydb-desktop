import BerryDriverKit
import BerryStore

/// What speaks for a place that entries of another one may have moved to.
public enum PlaceReason: Sendable, Equatable {
    /// The table or view has `count` of the `total` columns with entries.
    case columns(_ count: Int, of: Int)
    case similarName
    /// Of the same type, and the only column without an entry.
    case onlyOneLeft
}

/// Finds the places of entries in a schema, and where those that are gone may
/// have moved to.
struct AnnotatedSchema {
    enum Found {
        /// In the spelling of the schema.
        case here(SchemaAnnotation.Place)
        case noObject
        case noColumn(SchemaObjectKey)
        /// The schema does not tell. The object, where that is known.
        case unknown(SchemaObjectKey?)
    }

    struct Candidate {
        let key: SchemaObjectKey
        let columns: Set<String>
    }

    private let snapshot: SchemaSnapshot
    private let rule: NameRule
    private let covered: Set<String>?
    /// Where each object is in the snapshot.
    private var objects: PlaceIndex<Int>
    /// The names of the columns of an object, once an entry asked for one.
    private var columns: [Int: PlaceIndex<String>] = [:]

    /// - Parameter takesAnyCase: whether a table can also be found that
    ///   differs from the name in case alone, on MySQL and MariaDB. It is then
    ///   the only such table of the snapshot.
    init(_ snapshot: SchemaSnapshot, takesAnyCase: Bool = false) {
        self.snapshot = snapshot
        let rule = NameRule(
            engine: snapshot.engine, takesCasesForOne: snapshot.takesCasesForOne,
            takesTableCasesForOne: takesAnyCase && snapshot.takesCasesForOne ? true : nil
        )
        self.rule = rule
        covered = snapshot.limitedTo.map { schemas in Set(schemas.map { rule.folded(.object($0)) }) }
        objects = PlaceIndex(rule)
        for (index, object) in snapshot.objects.enumerated() { objects.insert(index, at: object.key.parts) }
    }

    func object(_ key: SchemaObjectKey) -> SchemaSnapshot.Object? { objects[key.parts].map { snapshot.objects[$0] } }

    mutating func find(_ place: SchemaAnnotation.Place) -> Found {
        guard place.isOfKnownKind else { return .unknown(nil) }
        guard let index = objects[place.object.parts] else {
            if let covered, let schema = place.object.database, !covered.contains(rule.folded(.object(schema))) { return .unknown(nil) }
            return .noObject
        }
        let object = snapshot.objects[index]
        guard let column = place.column else { return .here(SchemaAnnotation.Place(object: object.key)) }
        if columns[index] == nil { columns[index] = names(of: object) }
        if let name = columns[index]?[[.column(column)]] { return .here(SchemaAnnotation.Place(object: object.key, column: name)) }
        let isUnsure = snapshot.engine == .sqlite && object.unrecorded.contains("columns")
        return object.definition == nil || isUnsure ? .unknown(object.key) : .noColumn(object.key)
    }

    private func names(of object: SchemaSnapshot.Object) -> PlaceIndex<String> {
        var names = PlaceIndex<String>(rule)
        // SQLite has generated columns in the rules alone.
        for name in (object.definition?.columns ?? []).map(\.name) + (object.rules?.columns ?? []).map(\.name) {
            names.insert(name, at: [.column(name)])
        }
        return names
    }

    /// The tables and views that are read and have no entry.
    func candidates(besides used: Set<SchemaObjectKey>) -> [Candidate] {
        snapshot.objects.compactMap { object in
            guard !used.contains(object.key), let columns = object.definition?.columns else { return nil }
            return Candidate(key: object.key, columns: Set(columns.map { rule.folded(.column($0.name)) }))
        }
    }

    /// The table or view that has most of the described columns, by the limits
    /// that the comparison of two schemas has for a new name.
    func successor(
        of key: SchemaObjectKey, with columns: Set<String>, among free: [Candidate]
    ) -> (key: SchemaObjectKey, reason: PlaceReason)? {
        let own = Set(columns.map { rule.folded(.column($0)) })
        var best: (key: SchemaObjectKey, shared: Int, share: Double, likeness: Double)?
        for candidate in free where candidate.key.kind == key.kind {
            guard candidate.key.database == key.database || rule.isSame(.object(candidate.key.name), .object(key.name)) else { continue }
            // Without a described column the names alone can tell.
            let shared = own.intersection(candidate.columns).count
            let share = own.isEmpty ? 1 : Double(shared) / Double(own.count)
            guard share >= 0.7 else { continue }
            let likeness = NameLikeness.of(candidate.key.name, key.name)
            guard own.count > 2 || likeness >= 0.4 else { continue }
            if let best, (best.share, best.likeness) >= (share, likeness) { continue }
            best = (candidate.key, shared, share, likeness)
        }
        return best.map { (key: $0.key, reason: own.isEmpty ? .similarName : .columns($0.shared, of: own.count)) }
    }

    /// The column of the same type with the most similar name.
    ///
    /// - Parameter type: nil when it was not known, and then the names alone
    ///   can tell.
    /// - Parameter isOnly: whether one column is gone and one has no entry.
    func successor(of name: String, type: String?, among free: [SchemaDefinition.Column], isOnly: Bool) -> (name: String, reason: PlaceReason)? {
        let alike = free.filter { column in type.map { snapshot.engine.isSameType($0, column.type) } ?? true }
        let ranked = alike.map { (name: $0.name, likeness: NameLikeness.of($0.name, name)) }
        guard let best = ranked.max(by: { $0.likeness < $1.likeness }) else { return nil }
        if best.likeness >= 0.4 { return (name: best.name, reason: .similarName) }
        return isOnly && type != nil ? (name: best.name, reason: .onlyOneLeft) : nil
    }
}

extension SchemaSnapshot {
    /// Sorts entries by whether this schema has what they are about, as
    /// `SchemaAnnotations.unattached(in:)` does for those of a store. Each part
    /// keeps the order of `annotations`.
    ///
    /// `here` has the names in the spelling of this schema. Two entries can
    /// then be about one place and field: the one that was spelled like it
    /// counts, or else the first, and the other is in none of the parts.
    /// `gone` are those whose table, view or column this schema does not have,
    /// also when the account may not see it. `unknown` are those it cannot
    /// tell of, as in a schema or a table that was not read, or of a kind that
    /// a later version added.
    public func placing(
        _ annotations: [SchemaAnnotation]
    ) -> (here: [SchemaAnnotation], gone: [SchemaAnnotation], unknown: [SchemaAnnotation]) {
        var schema = AnnotatedSchema(self)
        var here: [SchemaAnnotation] = [], gone: [SchemaAnnotation] = [], unknown: [SchemaAnnotation] = []
        var known: [String: (index: Int, isExact: Bool)] = [:]
        for entry in annotations {
            switch schema.find(entry.place) {
            case .noObject, .noColumn: gone.append(entry)
            case .unknown: unknown.append(entry)
            case .here(let place):
                let placed = entry.moved(to: place)
                // By the characters, as the index has them.
                let key = PlaceIndex<Int>.key(placed.parts), isExact = key == PlaceIndex<Int>.key(entry.parts)
                if let former = known[key] {
                    guard isExact, !former.isExact else { continue }
                    here[former.index] = placed
                    known[key] = (index: former.index, isExact: true)
                } else {
                    known[key] = (index: here.count, isExact: isExact)
                    here.append(placed)
                }
            }
        }
        return (here: here, gone: gone, unknown: unknown)
    }
}
