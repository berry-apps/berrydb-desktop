import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// Reads and changes the names and descriptions of one database of a
/// connection, the answers to what was found in it, and what people said about
/// its relationships. It opens no connection. The store is read and written on
/// the thread of the caller.
public struct SchemaAnnotations: Sendable {
    public enum Refusal: Error, Equatable {
        /// More Unicode code points than a text of its kind can have.
        case tooLong(limit: Int)
        case notOneLine
        /// SQLite allows a column whose name is empty. The store has no place
        /// for it beside its table.
        case unnamed
        /// A person confirms a text, or dismisses a finding with it. A name or
        /// a description cannot be dismissed, and a target that a column does
        /// not refer to cannot be confirmed.
        case otherState
    }

    private let store: BerryStore
    private let profileID: UUID
    private let catalog: String?
    private let engine: SchemaSnapshot.Engine
    private let rule: NameRule
    private let opened: ConnectionProfile?

    /// - Parameter catalog: nil where the names carry the database, as on
    ///   MySQL, and for a file. Pass it as the server writes it: the collation
    ///   of a server, which decides whether two of its databases can differ in
    ///   case alone, is not known here.
    /// - Parameter collation: of the database. On SQL Server it says whether
    ///   the case of a name counts, which it does when this is nil.
    /// - Parameter opened: the connection as a window has it open. The texts
    ///   are read and written for where it leads, also after the saved one was
    ///   edited to lead elsewhere. Nil without a window, for the saved one.
    public init(
        store: BerryStore, profileID: UUID, catalog: String?, engine: SchemaSnapshot.Engine, collation: String? = nil,
        opened: ConnectionProfile? = nil
    ) {
        self.store = store
        self.profileID = profileID
        self.catalog = catalog
        self.engine = engine
        self.opened = opened
        rule = NameRule(engine: engine, takesCasesForOne: engine.takesCasesForOne(collation: collation))
    }

    /// Also the answers to findings and about relationships. A list of names
    /// and descriptions leaves them out by `SchemaAnnotation.Field.isAnswer`.
    public func all() throws -> [SchemaAnnotation] {
        let catalog = try storedCatalog()
        return try entries(store.schemaAnnotations(profileID: profileID, catalog: catalog), of: catalog)
    }

    /// - Parameter catalog: the database that `records` are kept under.
    private func entries(_ records: [SchemaAnnotationRecord], of catalog: String?) throws -> [SchemaAnnotation] {
        let place = try store.annotationPlace(profileID: profileID, catalog: catalog, opened: opened)
        return records.map { SchemaAnnotation($0, now: place) }
    }

    /// The names and descriptions of one table or view with its columns, found
    /// as the server compares names. The others are not read.
    package func annotations(of object: SchemaObjectKey) throws -> ObjectAnnotations {
        let catalog = try storedCatalog()
        func names(of object: SchemaObjectKey) throws -> [SchemaAnnotationRecord] {
            try store.schemaAnnotations(profileID: profileID, catalog: catalog, of: object)
                .filter { SchemaAnnotation.Field(rawValue: $0.field).isNameOrDescription }
        }
        var records = try names(of: object)
        if records.isEmpty, rule.takesTableCasesForOne {
            // What stands under this very name is no name or description, if
            // anything, and would be found before those in another spelling.
            var objects = PlaceIndex<SchemaObjectKey>(rule)
            for known in try store.annotatedObjects(profileID: profileID, catalog: catalog) where known != object {
                objects.insert(known, at: known.parts)
            }
            if let known = objects[object.parts] { records = try names(of: known) }
        }
        return ObjectAnnotations(try entries(records, of: catalog), rule: rule)
    }

    /// What other databases of the connection have for `objects`, as after the
    /// connection was changed to open another database. Nothing once this one
    /// has names of its own: a server can hold several databases with the same
    /// tables, each with its own names.
    ///
    /// Answers are left out. Names are about the structure, which the two can
    /// share. An answer to a finding is about the state of one database: a
    /// counter that may run out in a test database may not in production. The
    /// offer is one of names, so it leaves out what was said about
    /// relationships too.
    ///
    /// A text in a field of a later version is no name, so it neither ends the
    /// offer here nor makes one there. It goes along with the names, since
    /// nothing offers it once they are here.
    package func keptElsewhere(for objects: [SchemaObjectKey]) throws -> [(catalog: String, annotations: [SchemaAnnotation])] {
        guard try !all().contains(where: { $0.place.isOfKnownKind && $0.field.isNameOrDescription }) else { return [] }
        var here = PlaceIndex<SchemaObjectKey>(rule)
        for object in objects { here.insert(object, at: object.parts) }
        return try ofOtherDatabases().compactMap { other -> (catalog: String, annotations: [SchemaAnnotation])? in
            let entries = other.annotations.filter { !$0.field.isAnswer && here[$0.place.object.parts] != nil }
            return entries.contains { $0.field.isNameOrDescription } ? (catalog: other.catalog, annotations: entries) : nil
        }
    }

    /// What the other databases of the connection have. Of the places of a
    /// kind that a later version added there is only the number of entries,
    /// without those that `screens` show.
    /// Nothing where the names carry the database: `all` has them then.
    package func ofOtherDatabases(
        shownBy screens: SchemaAnnotation.Screens = SchemaAnnotation.Screens()
    ) throws -> [(catalog: String, annotations: [SchemaAnnotation], ofLaterKinds: Int)] {
        guard let own = try storedCatalog() else { return [] }
        return try store.annotatedCatalogs(profileID: profileID).compactMap(\.catalog).filter { $0 != own }.map { catalog in
            let all = try entries(store.schemaAnnotations(profileID: profileID, catalog: catalog), of: catalog)
            let known = all.filter(\.place.isOfKnownKind)
            let later = all.filter { !$0.place.isOfKnownKind && !$0.isShown(by: screens) }
            return (catalog: catalog, annotations: known, ofLaterKinds: later.count)
        }
    }

    /// The database in the spelling of its entries: a profile and a server can
    /// write its name in different cases.
    private func storedCatalog() throws -> String? {
        guard rule.takesCasesForOne, catalog != nil else { return catalog }
        var catalogs = PlaceIndex<String?>(rule)
        for known in try store.annotatedCatalogs(profileID: profileID) { catalogs.insert(known.catalog, at: [.object(known.catalog)]) }
        return catalogs[[.object(catalog)]] ?? catalog
    }

    // MARK: Changing

    /// One text as a person leaves it.
    public struct Edit: Sendable {
        public let place: SchemaAnnotation.Place
        public let field: SchemaAnnotation.Field
        /// Empty to remove the entry.
        public let value: String
        /// The value the person had before them, nil for none.
        public let former: String?
        /// `confirmed`, or `dismissed` for a finding and for
        /// `Field.refersNotTo`.
        public let state: SchemaAnnotation.State
        /// The state of `former`. Nil when it does not matter.
        public let formerState: SchemaAnnotation.State?

        public init(
            place: SchemaAnnotation.Place, field: SchemaAnnotation.Field, value: String, former: String?,
            state: SchemaAnnotation.State = .confirmed, formerState: SchemaAnnotation.State? = nil
        ) {
            self.place = place
            self.field = field
            self.value = value
            self.former = former
            self.state = state
            self.formerState = formerState
        }
    }

    /// A person's own words. Nothing is saved when one of them is refused. The
    /// same words with another state are a change too.
    ///
    /// A text that was changed since the person saw it, as in another window,
    /// is not overwritten. It is returned, and the others are saved. `mine` is
    /// then what is stored, nil when the entry was removed, and `theirs` is
    /// the text of the person, empty to remove the entry. To save it all the
    /// same, pass the value of `mine` as the former one.
    ///
    /// - Parameter seen: what the person had before them. A place that is not
    ///   in it is confirmed without anything to compare later.
    public func confirm(
        _ edits: [Edit], by author: String?, seen: [SchemaAnnotation.Place: AnnotationFacts], at date: Date
    ) throws -> [AnnotationMerge.Conflict] {
        try confirmReversibly(edits, by: author, seen: seen, at: date).conflicts
    }

    /// The same, with what `putBack` needs to undo it: one step for each text
    /// that was changed. Texts that are read afterwards can be those of
    /// another window already.
    public func confirmReversibly(
        _ edits: [Edit], by author: String?, seen: [SchemaAnnotation.Place: AnnotationFacts], at date: Date
    ) throws -> (conflicts: [AnnotationMerge.Conflict], steps: [Reversal]) {
        let date = SchemaAnnotationRecord.stored(date)
        let author = try AnnotationText.checked(author: author)
        let texts = try edits.map { edit -> (value: String, former: String) in
            guard !edit.place.object.name.isEmpty, edit.place.column?.isEmpty != true else { throw Refusal.unnamed }
            guard edit.field.takes(edit.state) else { throw Refusal.otherState }
            return (value: try AnnotationText.checked(edit.value, as: edit.field), former: edit.former ?? "")
        }
        return try write {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: (conflicts: [AnnotationMerge.Conflict], steps: [Reversal])) in
            var records: [SchemaAnnotationRecord?] = entries
            var places: [(spot: Int, edit: Edit)] = []
            var index = entryIndex(entries)
            var changed: Set<Int> = []
            var deleted: [Int64] = []
            var conflicts: [AnnotationMerge.Conflict] = []
            for (edit, text) in zip(edits, texts) {
                let parts = edit.place.parts + [.word(edit.field.rawValue)]
                let known = index[parts]
                let stored = known.flatMap { records[$0] }
                // The entry stays under the name it has. Both are one here.
                var annotation = SchemaAnnotation(
                    place: stored?.subject ?? edit.place, field: edit.field, value: text.value, state: edit.state, source: .person,
                    author: author, changedAt: date, seen: seen[edit.place]
                )
                let value = stored?.value ?? ""
                // Somebody else can have written the same and meant the other.
                let state = stored.map { SchemaAnnotation.State(rawValue: $0.state) }
                let isOpposed = state.map { $0.isOfAPerson && $0 != edit.state } ?? false
                let isAsSeen = value == text.former && (state == nil || edit.formerState == nil || state == edit.formerState)
                guard isAsSeen || (value == text.value && !isOpposed) else {
                    conflicts.append(AnnotationMerge.Conflict(mine: stored.map { SchemaAnnotation($0) }, theirs: annotation))
                    continue
                }
                guard !text.value.isEmpty else {
                    if let known {
                        places.append((known, edit))
                        if let id = stored?.id { deleted.append(id) }
                        records[known] = nil
                    }
                    continue
                }
                if let stored { annotation.keepUnknownKeys(of: SchemaAnnotation(stored)) }
                let spot = known ?? records.count
                if known == nil {
                    records.append(nil)
                    index.insert(spot, at: parts)
                }
                var record = stored ?? annotation.record(of: profileID)
                record.take(annotation)
                records[spot] = record
                changed.insert(spot)
                places.append((spot, edit))
            }
            var known: Set<Int> = []
            let steps = places.filter { known.insert($0.spot).inserted }.compactMap { spot, edit -> Reversal? in
                let left = records[spot].map { SchemaAnnotation($0) }
                let former = entries.indices.contains(spot) ? SchemaAnnotation(entries[spot]) : nil
                return left == former ? nil : Reversal(place: edit.place, field: edit.field, left: left, former: former)
            }
            return (save: changed.sorted().compactMap { records[$0] }, delete: deleted, result: (conflicts, steps))
        }
    }

    /// One text as a change left it, and as it was before.
    public struct Reversal: Sendable, Equatable {
        public let place: SchemaAnnotation.Place
        public let field: SchemaAnnotation.Field
        /// As it was read after the change. Nil when the change removed it.
        public let left: SchemaAnnotation?
        /// As it was read before the change. Nil when there was none.
        public let former: SchemaAnnotation?

        public init(place: SchemaAnnotation.Place, field: SchemaAnnotation.Field, left: SchemaAnnotation?, former: SchemaAnnotation?) {
            self.place = place
            self.field = field
            self.left = left
            self.former = former
        }
    }

    /// Undoes changes: each text is again as it was, with its state, source,
    /// author, date and the server it was written for. `confirm` cannot do
    /// that, since it makes every text a person's own, and `apply` lets no
    /// suggestion replace a confirmation.
    ///
    /// All of it is saved at once or nothing. A text that is not as the change
    /// left it, since another window has changed it, stays and is returned. A
    /// comment of the database that `noteComments` noted since is no change of
    /// the text, and the text that comes back stands beside it too. The places
    /// can be in the spelling of a schema, as `placing(_:)` gives them.
    public func putBack(_ steps: [Reversal]) throws -> [Reversal] {
        guard steps.allSatisfy({ !$0.place.object.name.isEmpty && $0.place.column?.isEmpty != true }) else { throw Refusal.unnamed }
        return try write(keepsPlaces: true) {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: [Reversal]) in
            let index = entryIndex(entries)
            var save: [SchemaAnnotationRecord] = [], gone: [Int64] = [], staying: [Reversal] = []
            for step in steps {
                let stored = index[step.place.parts + [.word(step.field.rawValue)]].map { entries[$0] }
                let now = stored.map { SchemaAnnotation($0) }
                // A spelling that the engine takes for the same is no change.
                guard now?.moved(to: step.place).besideAnyComment == step.left?.moved(to: step.place).besideAnyComment else {
                    staying.append(step)
                    continue
                }
                if var former = step.former {
                    if let noted = now?.seen?.comment, noted != step.left?.seen?.comment { former.seen?.comment = noted }
                    var record = stored ?? former.record(of: profileID)
                    record.take(former)
                    record.place = former.writtenAt
                    save.append(record)
                } else if let id = stored?.id {
                    gone.append(id)
                }
            }
            return (save: save, delete: gone, result: staying)
        }
    }

    /// Gives the entries of a table with all its columns, indexes and
    /// constraints, or those of one column, another place. An entry whose new
    /// place has one already stays where it is, and nothing is overwritten.
    /// Returns how many stay.
    ///
    /// - Parameter texts: only these of them, where the others belong to what
    ///   is at `old` now. Nil for all.
    /// - Parameter isRenamed: whether nothing is at `old` any more and `new` is
    ///   the same table or column under another name. What relationships refer
    ///   to there then gets the new name as with `follow`. One that refers to
    ///   `new` already is not in doubt: a person can have decided it since.
    @discardableResult
    public func move(
        _ old: SchemaAnnotation.Place, to new: SchemaAnnotation.Place, only texts: [SchemaAnnotation]? = nil, isRenamed: Bool = false
    ) throws -> Int {
        guard !new.object.name.isEmpty, new.column?.isEmpty != true else { throw Refusal.unnamed }
        let meant = texts.map { Set($0.map { AnnotationMerge.Conflict.ID(place: $0.place, field: $0.field) }) }
        return try change { records in
            let objects = folded(old.column == nil ? old.object.withParts : [old.object])
            let staying = relocate(&records) { record in
                let place = record.subject
                if let meant, !meant.contains(.init(place: place, field: SchemaAnnotation.Field(rawValue: record.field))) { return nil }
                guard objects.contains(rule.folded(place.object.parts)) else { return nil }
                guard let column = old.column else { return self.place(place, movedTo: new.object) }
                return place.column != nil && rule.isSame(.column(place.column), .column(column)) ? new : nil
            }.staying
            guard isRenamed, !old.isPart else { return staying }
            let table = TableRef(database: old.object.database, name: old.object.name)
            if let former = old.column, let column = new.column {
                _ = retarget([(from: former, to: column)], of: table, in: &records, doubtsFormer: false)
            } else {
                _ = retarget(table, to: TableRef(database: new.object.database, name: new.object.name), in: &records, doubtsFormer: false)
            }
            return staying
        }
    }

    /// For each place the entries that `move` takes along from it, also when
    /// they have its name in another spelling.
    package func texts(at places: [SchemaAnnotation.Place]) throws -> [[SchemaAnnotation]] {
        let ofObject = Dictionary(grouping: try all()) { rule.folded($0.place.object.parts) }
        return places.map { place in
            guard let column = place.column else { return place.object.withParts.flatMap { ofObject[rule.folded($0.parts)] ?? [] } }
            let texts = ofObject[rule.folded(place.object.parts)] ?? []
            return texts.filter { $0.place.column != nil && rule.isSame(.column($0.place.column), .column(column)) }
        }
    }

    /// Brings `texts` over from another database of the connection. Without a
    /// column in `new`, each keeps its own. One whose new place has one
    /// already stays there, as with `move`. Returns how many stay.
    package func take(_ texts: [SchemaAnnotation], from other: String, to new: SchemaAnnotation.Place) throws -> Int {
        guard !new.object.name.isEmpty, new.column?.isEmpty != true else { throw Refusal.unnamed }
        let taken = try write {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: [SchemaAnnotation]) in
            var index = entryIndex(entries)
            var save: [SchemaAnnotationRecord] = [], taken: [SchemaAnnotation] = []
            for text in texts {
                let moved = text.moved(to: new.column == nil ? place(text.place, movedTo: new.object) : new)
                guard index[moved.parts] == nil else { continue }
                index.insert(entries.count + save.count, at: moved.parts)
                save.append(moved.record(of: profileID))
                taken.append(text)
            }
            return (save: save, delete: [], result: taken)
        }
        // Afterwards: should it fail, a text is there twice and not lost.
        _ = try remove(taken, from: other)
        return texts.count - taken.count
    }

    /// Removes `texts` as a person saw them. One that was changed since then
    /// stays. Returns how many do.
    ///
    /// - Parameter other: another database of the connection that has them.
    package func remove(_ texts: [SchemaAnnotation], from other: String? = nil) throws -> Int {
        let seen = Dictionary(
            texts.map { (AnnotationMerge.Conflict.ID(place: $0.place, field: $0.field), $0) }, uniquingKeysWith: { first, _ in first }
        )
        return try write(to: other) {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Int) in
            var gone: [Int64] = [], staying = 0
            for record in entries {
                let entry = SchemaAnnotation(record)
                guard let text = seen[.init(place: entry.place, field: entry.field)] else { continue }
                if entry == text, let id = record.id { gone.append(id) } else { staying += 1 }
            }
            return (save: [], delete: gone, result: staying)
        }
    }

    /// After `changes` were made to a table from here: the entries go along
    /// with new names, as `move` does it. Those of a table or column that was
    /// removed stay.
    ///
    /// The server gave the new name to something that had another one, so an
    /// entry that was at that name before is about something that is gone, such
    /// as a column that was dropped. It stays and becomes a suggestion with
    /// nothing to compare, and its place is returned, so that a person can
    /// look at it.
    ///
    /// What an answer to a finding was given for is kept as a mark, in which a
    /// new name cannot be put, so such an answer can look out of date.
    ///
    /// The targets that relationships refer to get the new names too. One that
    /// named the new name before is as much in doubt as an entry there. Of a
    /// list of rejected targets that is this one alone, and the others count.
    ///
    /// - Parameter changes: whose tables name the schema that the entries
    ///   have, nil only where those have none.
    public func follow(_ changes: [SchemaChange]) throws -> [SchemaAnnotation.Place] {
        let steps = Self.renames(in: changes)
        guard !steps.isEmpty else { return [] }
        return try change { records in
            var inTheWay: [SchemaAnnotation.Place] = []
            for step in steps {
                let table = SchemaObjectKey(database: step.table.database, name: step.table.name, kind: SchemaObjectKind.table.rawValue)
                switch step.what {
                case .table(let name):
                    inTheWay += rename(table, to: name, in: &records)
                    let renamed = TableRef(database: step.table.database, name: name)
                    inTheWay += retarget(step.table, to: renamed, in: &records, doubtsFormer: true)
                case .columns(let columns):
                    inTheWay += rename(columns, of: table, in: &records)
                    inTheWay += retarget(columns, of: step.table, in: &records, doubtsFormer: true)
                case .parts(let kinds, let old, let new):
                    for kind in kinds { inTheWay += rename(old, to: new, of: table.of(kind: kind), in: &records) }
                }
            }
            var known: Set<SchemaAnnotation.Place> = []
            return inTheWay.filter { known.insert($0).inserted }
        }
    }

    /// Whether `follow` has anything to do for `changes`.
    package static func hasRenames(in changes: [SchemaChange]) -> Bool { !renames(in: changes).isEmpty }

    private func folded(_ objects: [SchemaObjectKey]) -> Set<String> { Set(objects.map { rule.folded($0.parts) }) }

    private func rename(
        _ table: SchemaObjectKey, to name: String, in records: inout [SchemaAnnotationRecord]
    ) -> [SchemaAnnotation.Place] {
        let old = folded(table.withParts)
        let new = folded(SchemaObjectKey(database: table.database, name: name, kind: table.kind).withParts)
        let moved = relocate(&records) { record in
            let place = record.subject
            guard old.contains(rule.folded(place.object.parts)) else { return nil }
            let renamed = SchemaObjectKey(database: place.object.database, name: name, kind: place.object.kind)
            return self.place(place, movedTo: renamed)
        }.moved
        return doubt(&records, besides: moved) { new.contains(rule.folded($0.object.parts)) }
    }

    /// The same column, index or constraint of `table`.
    ///
    /// MySQL gives a constraint whose name begins with that of the table and
    /// `_ibfk_` or `_chk_` a new name with the table
    /// (https://dev.mysql.com/doc/refman/8.4/en/rename-table.html). MariaDB
    /// does so for `_ibfk_` alone. Both tell upper from lower case there.
    /// Verified with RENAME TABLE and ALTER TABLE on MySQL 8.4.13 and MariaDB
    /// 11.8.10.
    private func place(_ place: SchemaAnnotation.Place, movedTo table: SchemaObjectKey) -> SchemaAnnotation.Place {
        let moved = place.moved(to: table), old = place.object.name
        let followed: [String] = switch engine {
        case .mysql: ["_ibfk_", "_chk_"]
        case .mariadb: ["_ibfk_"]
        case .postgres, .sqlserver, .sqlite: []
        }
        guard place.object.kind == SchemaAnnotation.Place.constraintKind, let name = place.column,
              followed.contains(where: { name.hasPrefix(old + $0) })
        else { return moved }
        return SchemaAnnotation.Place(object: moved.object, column: table.name + name.dropFirst(old.count))
    }

    /// Of an index or a constraint, which `object` has the kind of.
    private func rename(
        _ old: String, to new: String, of object: SchemaObjectKey, in records: inout [SchemaAnnotationRecord]
    ) -> [SchemaAnnotation.Place] {
        let key = rule.folded(object.parts)
        func isNamed(_ name: String, _ place: SchemaAnnotation.Place) -> Bool {
            place.column != nil && rule.isSame(.column(place.column), .column(name)) && rule.folded(place.object.parts) == key
        }
        let moved = relocate(&records) { record in
            isNamed(old, record.subject) ? SchemaAnnotation.Place(object: record.subject.object, column: new) : nil
        }.moved
        return doubt(&records, besides: moved) { isNamed(new, $0) }
    }

    private func rename(
        _ columns: [(from: String, to: String)], of table: SchemaObjectKey, in records: inout [SchemaAnnotationRecord]
    ) -> [SchemaAnnotation.Place] {
        let object = rule.folded(table.parts), constraints = rule.folded(table.of(kind: SchemaAnnotation.Place.constraintKind).parts)
        func newName(_ column: String) -> String? { columns.first { rule.isSame(.column($0.from), .column(column)) }?.to }
        let moved = relocate(&records) { record in
            let place = record.subject
            if rule.folded(place.object.parts) == constraints { return place.renamingColumns(newName) }
            guard rule.folded(place.object.parts) == object, let name = place.column.flatMap(newName) else { return nil }
            return SchemaAnnotation.Place(object: place.object, column: name)
        }.moved
        // The key of the table is the same one under its new name.
        for index in records.indices where records[index].column == nil && rule.folded(records[index].subject.object.parts) == object {
            var annotation = SchemaAnnotation(records[index])
            guard let key = annotation.seen?.primaryKey, key.contains(where: { newName($0) != nil }) else { continue }
            annotation.seen?.primaryKey = key.map { newName($0) ?? $0 }.sorted()
            records[index].take(annotation)
        }
        let names = Set(columns.map { rule.folded(.column($0.to)) })
        func isNew(_ column: String) -> Bool { names.contains(rule.folded(.column(column))) }
        return doubt(&records, besides: moved) { place in
            let key = rule.folded(place.object.parts)
            // One without a name goes by its columns, and is of a column that
            // is gone when it has one of the new names already.
            if key == constraints { return place.renamingColumns { isNew($0) ? $0 : nil } != nil }
            return key == object && place.column.map(isNew) == true
        }
    }

    /// Makes suggestions of the entries at the places that `isThere` names,
    /// and returns those places.
    private func doubt(
        _ records: inout [SchemaAnnotationRecord], besides moved: Set<Int>, _ isThere: (SchemaAnnotation.Place) -> Bool
    ) -> [SchemaAnnotation.Place] {
        var places: [SchemaAnnotation.Place] = []
        for index in records.indices where !moved.contains(index) && isThere(records[index].subject) {
            var annotation = SchemaAnnotation(records[index])
            if annotation.state.isOfAPerson { annotation.state = .suggested }
            annotation.forgetSeen()
            records[index].take(annotation)
            places.append(annotation.place)
        }
        return places
    }

    private enum Renamed {
        case named(RelationshipTarget)
        /// It has the new name of something else.
        case inDoubt
        case other
    }

    private func isTable(_ target: RelationshipTarget, _ table: TableRef) -> Bool {
        rule.folded([.object(target.table.database), .object(target.table.name)])
            == rule.folded([.object(table.database), .object(table.name)])
    }

    /// - Parameter doubtsFormer: whether what has the new name already was
    ///   written before `new` got it.
    private func retarget(
        _ old: TableRef, to new: TableRef, in records: inout [SchemaAnnotationRecord], doubtsFormer: Bool
    ) -> [SchemaAnnotation.Place] {
        let isSameSchema = rule.isSame(.object(old.database), .object(new.database))
        return retarget(&records) { target in
            if isTable(target, old) {
                let renamed = TableRef(database: isSameSchema ? target.table.database : new.database, name: new.name)
                return .named(RelationshipTarget(table: renamed, columns: target.columns))
            }
            return doubtsFormer && isTable(target, new) ? .inDoubt : .other
        }
    }

    /// - Parameter doubtsFormer: as for a table.
    private func retarget(
        _ columns: [(from: String, to: String)], of table: TableRef, in records: inout [SchemaAnnotationRecord], doubtsFormer: Bool
    ) -> [SchemaAnnotation.Place] {
        retarget(&records) { target in
            guard isTable(target, table) else { return .other }
            let new = target.columns.map { column in columns.first { rule.isSame(.column($0.from), .column(column)) }?.to }
            let hasNewName = zip(target.columns, new).contains { column, name in
                name == nil && columns.contains { rule.isSame(.column($0.to), .column(column)) }
            }
            if hasNewName { return doubtsFormer ? .inDoubt : .other }
            guard new.contains(where: { $0 != nil }) else { return .other }
            return .named(RelationshipTarget(table: target.table, columns: zip(target.columns, new).map { $1 ?? $0 }))
        }
    }

    /// Gives the targets of relationships new names, in whatever state they
    /// are, and returns the places of those that are in doubt.
    private func retarget(
        _ records: inout [SchemaAnnotationRecord], _ renamed: (RelationshipTarget) -> Renamed
    ) -> [SchemaAnnotation.Place] {
        var places: [SchemaAnnotation.Place] = []
        for index in records.indices where SchemaAnnotation.Field(rawValue: records[index].field).isRelationship {
            var annotation = SchemaAnnotation(records[index]), isInDoubt = false
            let isList = annotation.field == .refersNotTo
            let value = RelationshipTarget.changing(annotation.value, by: rule) { line in
                switch line.target.map(renamed) {
                case .named(let new)?: line.refer(to: new)
                case .inDoubt?:
                    isInDoubt = true
                    if isList { line.isInDoubt = true }
                case .other?, nil: break
                }
            }
            guard isInDoubt || value != annotation.value else { continue }
            annotation.value = value
            if isInDoubt {
                if !isList {
                    if annotation.state.isOfAPerson { annotation.state = .suggested }
                    annotation.forgetSeen()
                }
                places.append(annotation.place)
            }
            records[index].take(annotation)
        }
        return places
    }

    /// After comments were written from here, so that they do not make what
    /// was confirmed look out of date. Nil for a comment that was removed.
    /// It reads all entries once, so pass the comments of a script together.
    public func noteComments(_ comments: [(SchemaAnnotation.Place, String?)]) throws {
        guard !comments.isEmpty else { return }
        let marks = Dictionary(
            comments.map { (rule.folded($0.parts), AnnotationFacts.mark(ofComment: $1 ?? "")) }, uniquingKeysWith: { $1 }
        )
        try change { records in
            for index in records.indices {
                guard let mark = marks[rule.folded(records[index].subject.parts)] else { continue }
                var annotation = SchemaAnnotation(records[index])
                guard annotation.seen != nil, !annotation.field.isAnswer else { continue }
                annotation.seen?.comment = mark
                records[index].take(annotation)
            }
        }
    }

    /// Every change goes through here, so that each is written for where the
    /// connection leads.
    ///
    /// - Parameter other: another database of the connection than this one.
    private func write<Result>(
        to other: String? = nil, keepsPlaces: Bool = false,
        _ change: ([SchemaAnnotationRecord]) throws -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Result)
    ) throws -> Result {
        try store.changeSchemaAnnotations(
            profileID: profileID, catalog: other ?? storedCatalog(), keepsPlaces: keepsPlaces, opened: opened, change
        )
    }

    /// Saves the records that `edit` changes.
    private func change<Result>(_ edit: (inout [SchemaAnnotationRecord]) throws -> Result) throws -> Result {
        try write {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Result) in
            var records = entries
            let result = try edit(&records)
            return (save: zip(records, entries).filter { $0 != $1 }.map { $0.0 }, delete: [], result: result)
        }
    }

    /// All at once, so that two names can be swapped. Returns which entries
    /// have a new place, and how many stay because theirs is taken.
    private func relocate(
        _ records: inout [SchemaAnnotationRecord], _ target: (SchemaAnnotationRecord) -> SchemaAnnotation.Place?
    ) -> (moved: Set<Int>, staying: Int) {
        var moves: [Int: SchemaAnnotation.Place] = [:]
        for index in records.indices { moves[index] = target(records[index]) }
        let wanted = moves.count
        // One that stays can be in the way of another.
        while true {
            var taken: Set<String> = []
            for index in records.indices where moves[index] == nil { taken.insert(rule.folded(records[index].parts)) }
            let blocked = moves.keys.sorted().filter { index in
                guard let place = moves[index] else { return false }
                return !taken.insert(rule.folded(place.parts + [.word(records[index].field)])).inserted
            }
            if blocked.isEmpty { break }
            for index in blocked { moves[index] = nil }
        }
        for (index, place) in moves { records[index].subject = place }
        return (moved: Set(moves.keys), staying: wanted - moves.count)
    }

    private func entryIndex(_ records: [SchemaAnnotationRecord]) -> PlaceIndex<Int> {
        var index = PlaceIndex<Int>(rule)
        for (place, record) in records.enumerated() { index.insert(place, at: record.parts) }
        return index
    }

    private struct Rename {
        enum What {
            case table(to: String)
            case columns([(from: String, to: String)])
            /// By the kinds that their entries have.
            case parts([String], from: String, to: String)
        }

        let table: TableRef
        var what: What
    }

    /// The columns of a table are renamed together: MySQL swaps two names in
    /// one statement.
    private static func renames(in changes: [SchemaChange]) -> [Rename] {
        var renames: [Rename] = []
        func rename(_ table: TableRef, _ old: String, _ new: String) {
            guard old != new else { return }
            if let last = renames.last, case .columns(let columns) = last.what, last.table == table {
                renames[renames.count - 1].what = .columns(columns + [(from: old, to: new)])
            } else {
                renames.append(Rename(table: table, what: .columns([(from: old, to: new)])))
            }
        }
        for change in changes {
            switch change {
            case .renameTable(let table, let name): renames.append(Rename(table: table, what: .table(to: name)))
            case .renameColumn(let table, let old, let new): rename(table, old, new)
            // MySQL and MariaDB rename a column with it
            // (https://dev.mysql.com/doc/refman/8.4/en/alter-table.html).
            case .alterColumn(let table, let old, let new): rename(table, old.name, new.name)
            case .renameIndex(let table, let old, let new):
                renames.append(Rename(table: table, what: .parts([SchemaAnnotation.Place.indexKind], from: old, to: new)))
            // The index of a unique constraint gets the new name with it
            // (https://www.postgresql.org/docs/current/sql-altertable.html).
            case .renameConstraint(let table, let old, let new):
                let kinds = [SchemaAnnotation.Place.constraintKind, SchemaAnnotation.Place.indexKind]
                renames.append(Rename(table: table, what: .parts(kinds, from: old, to: new)))
            // A copy of a table on SQLite is made under the names of before.
            // Those that change are changes of their own.
            case .rebuildTable: break
            case .createTable, .dropTable, .addColumn, .dropColumn, .createIndex, .dropIndex, .addForeignKey, .dropForeignKey,
                 .addKey, .dropKey, .addCheck, .dropCheck:
                break
            }
        }
        return renames
    }

    // MARK: Entries without an object

    /// Entries whose object or column `snapshot` does not have, with the place
    /// they may have moved to and what speaks for it, nil without a candidate.
    /// A table or view that is gone is one place, with all its columns, indexes
    /// and constraints. What a snapshot does not cover, or could not read, is
    /// not listed; a table that the account may not see is.
    ///
    /// Of a table that is there, the answers to findings are not listed:
    /// `FindingAnswers.withoutFinding` has them. What was said about a
    /// relationship is listed where its column is gone. A table that has
    /// nothing but answers can still be the one that a name moved to.
    public func unattached(
        in snapshot: SchemaSnapshot
    ) throws -> [(place: SchemaAnnotation.Place, candidate: SchemaAnnotation.Place?, reason: PlaceReason?)] {
        var known = AnnotatedSchema(snapshot)
        var gone: [SchemaObjectKey: Set<String>] = [:]
        var ownersOfParts: Set<SchemaObjectKey> = []
        var used: Set<SchemaObjectKey> = []
        var lost: [SchemaObjectKey: [String: String?]] = [:]
        var described: [SchemaObjectKey: Set<String>] = [:]
        for entry in try all() {
            let key = entry.place.object
            switch known.find(entry.place) {
            case .noObject where entry.place.isPart: ownersOfParts.insert(entry.place.owner)
            case .noObject: gone[key, default: []].formUnion(entry.place.column.map { [$0] } ?? [])
            case _ where entry.field.isFinding: break
            case .here where entry.field.isAnswer, .noPart where entry.field.isAnswer, .unknown where entry.field.isAnswer: break
            case .here(let place):
                used.insert(place.object)
                if let column = place.column { described[place.object, default: []].insert(column) }
            case .noPart(let object): used.insert(object)
            case .noColumn(let object):
                if !entry.field.isAnswer { used.insert(object) }
                guard let column = entry.place.column else { continue }
                let type = entry.seen?.type ?? lost[object]?[column].flatMap { $0 }
                lost[object, default: [:]].updateValue(type, forKey: column)
            case .unknown(let object): if let object { used.insert(object) }
            }
        }
        // The indexes of a materialized view go with the view, where that has a
        // name of its own.
        for owner in ownersOfParts where gone[owner] == nil && gone[owner.of(kind: SchemaObjectKind.view.rawValue)] == nil {
            gone[owner] = []
        }
        var found: [(place: SchemaAnnotation.Place, candidate: SchemaAnnotation.Place?, reason: PlaceReason?)] = []
        var free = known.candidates(besides: used)
        // Beyond this the comparison of two schemas offers no names either.
        if gone.count * free.count > SchemaComparison.mostPairs { free = [] }
        for (key, columns) in gone.sorted(by: { Self.isBefore($0.key, $1.key) }) {
            let candidate = known.successor(of: key, with: columns, among: free)
            free.removeAll { $0.key == candidate?.key }
            found.append((SchemaAnnotation.Place(object: key), candidate.map { SchemaAnnotation.Place(object: $0.key) }, candidate?.reason))
        }
        for (key, columns) in lost.sorted(by: { Self.isBefore($0.key, $1.key) }) {
            var free = (known.object(key)?.definition?.columns ?? []).filter { described[key]?.contains($0.name) != true }
            let isOnly = free.count == 1 && columns.count == 1
            for (column, type) in columns.sorted(by: { $0.key < $1.key }) {
                let candidate = known.successor(of: column, type: type, among: free, isOnly: isOnly)
                free.removeAll { $0.name == candidate?.name }
                found.append((
                    SchemaAnnotation.Place(object: key, column: column),
                    candidate.map { SchemaAnnotation.Place(object: key, column: $0.name) }, candidate?.reason
                ))
            }
        }
        return found
    }

    private static func isBefore(_ one: SchemaObjectKey, _ other: SchemaObjectKey) -> Bool {
        (one.database ?? "", one.name, one.kind) < (other.database ?? "", other.name, other.kind)
    }

    // MARK: Taking entries over

    /// What `file` would change here. Nothing is written.
    ///
    /// - Parameter schemas: the schema here for one of the file, where they
    ///   have different names. Without any, and with one schema on each side,
    ///   the two are taken for each other; `AnnotationMerge.schemas` says so.
    /// - Parameter snapshot: the schema of this database, where one is known.
    ///   With it a name is taken in the spelling of the server.
    public func merge(
        _ file: AnnotationFile.Contents, schemas: [String: String] = [:], in snapshot: SchemaSnapshot? = nil
    ) throws -> AnnotationMerge {
        let mine = try all()
        var known = snapshot.map { AnnotatedSchema($0, takesAnyCase: true) }
        let mapped = schemas.isEmpty ? Self.onlySchemas(of: file, in: snapshot) : schemas
        var withoutObject = 0, lost: Set<AnnotationMerge.Conflict.ID> = []
        var theirs = file.annotations.map { entry -> SchemaAnnotation in
            let object = entry.place.object
            let schema = object.database.map { mapped[$0] ?? $0 }
            var place = SchemaAnnotation.Place(
                object: SchemaObjectKey(database: schema, name: object.name, kind: object.kind), column: entry.place.column
            )
            switch known?.find(place) {
            case .here(let found)?: place = found
            // As `unattached` lists them.
            case .noColumn? where entry.field.isFinding: break
            case .noObject?, .noColumn?:
                withoutObject += 1
                lost.insert(.init(place: place, field: entry.field))
            // The table is known all the same, and with it its spelling.
            case .noPart(let table)?, .unknown(let table?)?: place = place.moved(to: table)
            case .unknown(nil)?, nil: break
            }
            var moved = entry.moved(to: place)
            if entry.field.isRelationship {
                let value = RelationshipTarget.changing(entry.value, by: rule) { line in
                    guard let target = line.target else { return }
                    let schema = target.table.database.map { mapped[$0] ?? $0 }
                    let here = RelationshipTarget(table: TableRef(database: schema, name: target.table.name), columns: target.columns)
                    line.refer(to: known?.spelled(here) ?? here)
                }
                moved.value = RelationshipTarget.list([value], by: rule)
            }
            if place.object.database != object.database { moved.forgetSchema(object.database) }
            // The types of another engine have other names.
            if file.engine != engine { moved.forgetSeen() }
            return moved
        }
        // Two schemas can become one, and two spellings.
        var leftOut = file.leftOut
        leftOut.add(AnnotationFile.removeRepeated(from: &theirs) { rule.folded($0) })
        return AnnotationMerge(
            mine: mine, theirs: theirs, rule: rule, schemas: mapped, withoutObject: snapshot == nil ? nil : withoutObject,
            lost: lost, leftOut: leftOut
        )
    }

    private static func onlySchemas(of file: AnnotationFile.Contents, in snapshot: SchemaSnapshot?) -> [String: String] {
        let theirs = Set(file.annotations.compactMap(\.place.object.database))
        let own = snapshot.map { $0.limitedTo ?? $0.schemas } ?? []
        guard theirs.count == 1, own.count == 1, let one = theirs.first, let other = own.first, one != other else { return [:] }
        return [one: other]
    }

    /// Saves what `merge` lists as added and updated, and the conflicts that
    /// were decided for the file. An entry that was changed since `merge` read
    /// it is left as it is; merging the file again shows it. Returns how many
    /// were saved, which is then less than `merge.saves`.
    public func apply(_ merge: AnnotationMerge) throws -> Int {
        try write {
            entries -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Int) in
            let index = entryIndex(entries)
            var save = merge.added.filter { index[$0.parts] == nil }.map { $0.record(of: profileID) }
            for (mine, theirs) in merge.replacements {
                guard let place = index.exactly(mine.parts), SchemaAnnotation(entries[place]) == mine else { continue }
                var record = entries[place]
                record.take(theirs)
                save.append(record)
            }
            return (save: save, delete: [], result: save.count)
        }
    }
}

private extension SchemaAnnotation {
    /// Without the mark of the comment that it was confirmed beside.
    var besideAnyComment: SchemaAnnotation {
        var other = self
        other.seen?.comment = nil
        return other
    }
}
