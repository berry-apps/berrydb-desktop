import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// Where a recorded change came from, as far as the query history tells.
enum SchemaChangeOrigin: Equatable, Sendable {
    /// The one statement that names the object and does what was found.
    case made(SchemaChangeOrigins.Statement)
    /// Statements that fit, oldest first, when several do or when one does
    /// not say enough.
    case possibly([SchemaChangeOrigins.Statement])
    /// `isUnsettled` says that one fits of which it is not known whether its
    /// transaction was saved.
    case notFound(isUnsettled: Bool)
    /// None fits, and part of the period is not in the history.
    case unknown
}

/// The statements that ran between the reading that found a change and the
/// one before it, and which of its parts each one accounts for. Worked out
/// each time from the query history, so that nothing of a statement is kept
/// once the history is cleared. Time alone never makes a statement fit: it
/// has to name the object and to do what was found.
struct SchemaChangeOrigins: Equatable, Sendable {
    struct Statement: Equatable, Sendable, Identifiable {
        let id: UUID
        let sql: String
        let at: Date
        let database: String?
        /// Whether what it did is known to have been saved.
        let isSaved: Bool
        let changes: [SchemaStatement.Change]

        init(_ entry: QueryHistoryEntry, driver: DriverID) {
            id = entry.id
            sql = entry.sql
            at = entry.startedAt
            database = entry.databaseName
            isSaved = entry.transactionState == .saved
            changes = SchemaStatement.changes(in: entry.sql, driver: driver)
        }

        static func == (one: Self, other: Self) -> Bool { one.id == other.id }
    }

    /// What a name in a statement is compared with.
    struct Place: Equatable, Sendable {
        let driver: DriverID
        /// The database whose schema is recorded, where a schema is not one
        /// itself.
        let database: String?
        /// How many recorded tables and views have a name, removed ones
        /// included; nil when only some of the schemas are recorded.
        let namesakes: [String: Int]?
    }

    enum Reading: Equatable, Sendable {
        case notLogged
        case known(SchemaChangeOrigins)
    }

    /// The start of the reading before the change; nil when it is not known.
    let after: Date?
    /// The start of the reading that found it.
    let until: Date
    /// Whether the history holds every statement logged since `after`.
    let isComplete: Bool
    let statements: [Statement]
    let place: Place

    /// One origin, for `rows` of a group or for all of it when nil.
    struct Part: Equatable, Sendable {
        var rows: [SchemaChangeRow]?
        let origin: SchemaChangeOrigin
    }

    func parts(of group: SchemaChangeGroup) -> [Part] {
        switch group.change {
        case .added: return [Part(rows: nil, origin: findOrigin(of: .object(.added), in: group.id))]
        case .removed: return [Part(rows: nil, origin: findOrigin(of: .object(.removed), in: group.id))]
        case .changed, nil: break
        }
        var parts: [Part] = []
        for row in group.rows {
            let origin = findOrigin(of: .row(row), in: group.id)
            if let known = parts.firstIndex(where: { $0.origin == origin }) {
                parts[known].rows?.append(row)
            } else {
                parts.append(Part(rows: [row], origin: origin))
            }
        }
        if parts.count == 1 { parts[0].rows = nil }
        return parts
    }

    /// Whether `statement` is given as the origin, or as a possible one, of
    /// something in `group`.
    func names(_ statement: UUID, in group: SchemaChangeGroup) -> Bool {
        parts(of: group).contains { part in
            switch part.origin {
            case .made(let one): one.id == statement
            case .possibly(let several): several.contains { $0.id == statement }
            case .notFound, .unknown: false
            }
        }
    }

    // MARK: Matching

    private enum Item {
        case object(SchemaChangeKind)
        case row(SchemaChangeRow)
    }

    private enum Fit: Comparable {
        case possible, exact
    }

    private func findOrigin(of item: Item, in object: SchemaObjectKey) -> SchemaChangeOrigin {
        var fitting: [(statement: Statement, fit: Fit)] = []
        var isUnsettled = false
        for statement in statements {
            guard let fit = statement.changes.compactMap({ match($0, of: statement, with: item, in: object) }).max() else { continue }
            if statement.isSaved { fitting.append((statement, fit)) } else { isUnsettled = true }
        }
        guard let only = fitting.first else { return isComplete ? .notFound(isUnsettled: isUnsettled) : .unknown }
        // Something that was undone later is there again by another hand.
        if fitting.count == 1, only.fit == .exact, !isUndone(item, in: object, after: only.statement) { return .made(only.statement) }
        return .possibly(fitting.map(\.statement))
    }

    private func isUndone(_ item: Item, in object: SchemaObjectKey, after statement: Statement) -> Bool {
        guard let opposite = Self.reversed(item) else { return false }
        return statements.contains { other in
            other.at > statement.at && other.changes.contains { match($0, of: other, with: opposite, in: object) != nil }
        }
    }

    private static func reversed(_ item: Item) -> Item? {
        func flipped(_ kind: SchemaChangeKind) -> SchemaChangeKind? {
            switch kind {
            case .added: .removed
            case .removed: .added
            case .changed: nil
            }
        }
        switch item {
        case .object(let kind): return flipped(kind).map(Item.object)
        case .row(let row): return flipped(row.kind).map { .row(SchemaChangeRow(kind: $0, subject: row.subject)) }
        }
    }

    private func match(
        _ change: SchemaStatement.Change, of statement: Statement, with item: Item, in object: SchemaObjectKey
    ) -> Fit? {
        guard let place = matchTarget(change.target, ranIn: statement.database, with: object),
              let action = Self.matchAction(change.action, with: item, ignoringCase: self.place.driver != .postgres) else { return nil }
        return change.isCertain ? min(place, action) : .possible
    }

    // MARK: Names

    /// Two spellings that differ in case may be one name, which only the
    /// server knows.
    private func same(_ name: String, _ other: String) -> Fit? {
        if name == other { return .exact }
        guard place.driver != .postgres, name.caseInsensitiveCompare(other) == .orderedSame else { return nil }
        return isSQLite ? .exact : .possible
    }

    private var isSQLite: Bool { place.driver == .sqlite || place.driver == .libsql }

    private func matchTarget(_ target: SchemaStatement.Target, ranIn database: String?, with object: SchemaObjectKey) -> Fit? {
        switch target {
        case .unnamed(let schema):
            // PostgreSQL has one index of a name in each schema, SQLite one
            // in all. The table it belonged to is not told.
            if isSQLite { return .exact }
            guard let place = matchDatabase(database) else { return nil }
            guard let schema else { return .possible }
            return object.database.flatMap { same(schema, $0) }.map { min($0, place) }
        case .schema(let name):
            return object.database.flatMap { same(name, $0) }
        case .object(let written):
            guard let name = same(written.name, object.name), let place = matchSchema(of: written, ranIn: database, with: object)
            else { return nil }
            return min(name, place)
        }
    }

    private func matchDatabase(_ database: String?) -> Fit? {
        guard !isSQLite, let own = place.database else { return .exact }
        return database.map { same($0, own) } ?? .possible
    }

    private func matchSchema(of written: SchemaStatement.Name, ranIn database: String?, with object: SchemaObjectKey) -> Fit? {
        if isSQLite {
            // Others are attached files, or hold temporary objects.
            return (written.schema ?? "main").lowercased() == (object.database ?? "main").lowercased() ? .exact : nil
        }
        if place.driver == .mysql {
            guard let own = object.database else { return .possible }
            return (written.schema ?? database).map { same($0, own) } ?? .possible
        }
        guard let inDatabase = matchDatabase(written.catalog ?? database) else { return nil }
        guard let schema = written.schema else {
            // The server looked the name up on a path that is not known
            // here. With one table of the name in all of the database there
            // is only one it can have found.
            return min(inDatabase, place.namesakes?[object.name.lowercased()] == 1 ? .exact : .possible)
        }
        return object.database.flatMap { same(schema, $0) }.map { min($0, inDatabase) }
    }

    // MARK: Effects

    private static func matchAction(_ action: SchemaStatement.Action, with item: Item, ignoringCase: Bool) -> Fit? {
        func same(_ name: String?, _ other: String) -> Fit? {
            guard let name else { return .possible }
            return name == other || ignoringCase && name.caseInsensitiveCompare(other) == .orderedSame ? .exact : nil
        }
        let row: SchemaChangeRow
        switch item {
        case .object(.added): return action == .created || action == .redefined ? .exact : nil
        case .object(.removed):
            if action == .dropped { return .exact }
            return action == .droppedWithDependents ? .possible : nil
        case .object(.changed): return nil
        case .row(let changed): row = changed
        }

        // What dropped and created the object again can have done all of it.
        if action == .created || action == .dropped { return action == .created ? .possible : nil }
        if action == .redefined { return .exact }
        switch (row.subject, action) {
        case (.columnOrder, .column), (.earlierDefinitionGone, _), (.unspecified, _): return .possible
        case let (.column(name), .column(step, written, traits)):
            switch (row.kind, step) {
            case (.added, .added), (.removed, .dropped): return same(written, name)
            case (.changed, .altered):
                guard same(written, name) != nil else { return nil }
                return covers(traits, row)
            default: return nil
            }
        case let (.column(name), .primaryKeyAdded(columns)) where row.kind == .changed:
            guard columns.contains(where: { same($0, name) != nil }) else { return nil }
            return row.attributes.allSatisfy { $0.name == .primaryKey || $0.name == .nullable } ? .exact : .possible
        case (.column, .constraint(.dropped, _)) where row.kind == .changed:
            return row.attributes.contains { $0.name == .primaryKey } ? .possible : nil
        case let (.index(name), .index(step, written)):
            switch (row.kind, step) {
            case (.added, .added), (.removed, .dropped): return same(written, name)
            case (.changed, _): return same(written, name).map { _ in .possible }
            default: return nil
            }
        case let (.index(name), .constraint(.dropped, written)) where row.kind == .removed: return same(written, name)
        // An index goes with its columns.
        case (.index, .column(.dropped, _, _)) where row.kind != .added: return .possible
        case let (.foreignKey(text), .foreignKeyAdded(columns)) where row.kind != .removed:
            // Written as `column → table.column`, or whole as
            // `(column, …) → table (column, …)`.
            let source = text.components(separatedBy: " → ").first ?? text
            guard source.hasPrefix("(") else { return columns.contains { same($0, source) != nil } ? .exact : nil }
            let own = source.dropFirst().dropLast().components(separatedBy: ", ")
            return own.count == columns.count && zip(columns, own).allSatisfy { same($0, $1) != nil } ? .exact : nil
        case (.foreignKey, .constraint(.altered, _)) where row.kind == .changed: return .possible
        case (.foreignKey, .constraint(.dropped, _)) where row.kind == .removed,
             (.foreignKey, .column(.dropped, _, _)) where row.kind == .removed,
             (.foreignKey, .droppedWithDependents) where row.kind == .removed: return .possible
        case (.constraint(.primaryKey, _), .primaryKeyAdded) where row.kind != .removed: return .exact
        case let (.constraint(_, name), .constraint(step, written)):
            switch (row.kind, step) {
            case (.added, .added), (.removed, .dropped), (.changed, .added): return same(written, name)
            case (.changed, .altered):
                let isState = row.attributes.allSatisfy { $0.name == .rule("enforced") || $0.name == .rule("validated") }
                return isState ? same(written, name) : nil
            default: return nil
            }
        // On MySQL a unique constraint is dropped as the index it is.
        case let (.constraint(.unique, name), .index(.dropped, written)) where row.kind == .removed: return same(written, name)
        case (.constraint, .column(.dropped, _, _)) where row.kind == .removed,
             (.constraint, .droppedWithDependents) where row.kind == .removed: return .possible
        default: return nil
        }
    }

    private static func covers(_ traits: Set<SchemaStatement.Trait>?, _ row: SchemaChangeRow) -> Fit? {
        guard let traits else { return .exact }
        let changed = Set(row.attributes.map { attribute -> SchemaStatement.Trait? in
            switch attribute.name {
            case .type: .type
            case .nullable: .nullable
            case .defaultValue: .defaultValue
            case .primaryKey, .columns, .unique, .rule: nil
            }
        })
        let covered = changed.filter { $0.map(traits.contains) ?? false }
        // A new type can bring another collation.
        guard !covered.isEmpty || traits.contains(.type) && row.attributes.contains(where: { $0.name == .rule("collation") })
        else { return nil }
        return covered.count == changed.count ? .exact : .possible
    }
}
