import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// Where a recorded change came from, as far as the query history tells.
enum SchemaChangeOrigin: Equatable, Sendable {
    /// The one statement that names the object and does what was found.
    case made(SchemaChangeOrigins.Statement)
    /// Statements that fit, oldest first, when several do or when one does
    /// not say enough.
    case possibly([SchemaChangeOrigins.Statement])
    /// The history holds the whole period, every statement in it was
    /// understood, and none fits.
    case notFound
    case unknown(Gap)

    /// Why it cannot be said that nothing here made the change.
    enum Gap: Equatable, Sendable {
        /// A statement fits of which it is not known whether it was carried
        /// out, or whether its transaction was saved.
        case unsettled
        /// Part of the period is not in the history.
        case incomplete
        /// A statement did the same to another table, from which this one can
        /// inherit it.
        case inherited
        /// What a statement did cannot be read from its text.
        case unread
    }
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
        let session: UUID?
        /// Whether it is known to have been carried out and saved. One that
        /// was stopped or failed is not, also when its transaction was saved.
        let isSaved: Bool
        /// Of one that failed, those it can have made all the same.
        let changes: [SchemaStatement.Change]

        init(_ entry: QueryHistoryEntry, driver: DriverID) {
            id = entry.id
            sql = entry.sql
            at = entry.startedAt
            database = entry.databaseName
            session = entry.sessionID
            isSaved = entry.status == ExecutedStatement.Status.success.rawValue && entry.transactionState == .saved
            let hasFailed = entry.status == ExecutedStatement.Status.failed.rawValue && !entry.hasUnknownEnd
            changes = hasFailed
                ? SchemaStatement.changes(leftByFailed: entry.sql, driver: driver) : SchemaStatement.changes(in: entry.sql, driver: driver)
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
    /// The end of the reading that found it, or its start in a change that
    /// does not say when that was. Rules can be read by a later pass than the
    /// rest, so the change can be younger than the start.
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
        /// It can have made the change, and its text does not tell. It is not
        /// named.
        case unclear
        /// It does so if the object inherits from the one it names.
        case inherited
        case possible, exact
    }

    private func findOrigin(of item: Item, in object: SchemaObjectKey) -> SchemaChangeOrigin {
        var fitting: [(statement: Statement, fit: Fit)] = []
        var isUnsettled = false
        var isUnread = false
        var isInherited = false
        for statement in statements {
            guard let fit = statement.changes.compactMap({ match($0, of: statement, with: item, in: object) }).max() else { continue }
            if fit == .unclear {
                isUnread = true
            } else if fit == .inherited {
                isInherited = true
            } else if statement.isSaved {
                fitting.append((statement, fit))
            } else {
                isUnsettled = true
            }
        }
        if let only = fitting.first {
            // Something that was undone later is there again by another hand.
            if fitting.count == 1, only.fit == .exact, !isUndone(item, in: object, after: only.statement) { return .made(only.statement) }
            return .possibly(fitting.map(\.statement))
        }
        if isUnsettled { return .unknown(.unsettled) }
        if !isComplete { return .unknown(.incomplete) }
        if isInherited { return .unknown(.inherited) }
        return isUnread ? .unknown(.unread) : .notFound
    }

    private func isUndone(_ item: Item, in object: SchemaObjectKey, after statement: Statement) -> Bool {
        let opposite = Self.reversed(item)
        return statements.contains { other in
            other.at > statement.at && other.changes.contains { change in
                match(change, of: other, with: opposite, in: object).map { $0 >= .possible } ?? false
            }
        }
    }

    private static func reversed(_ item: Item) -> Item {
        func flipped(_ kind: SchemaChangeKind) -> SchemaChangeKind {
            switch kind {
            case .added: .removed
            case .removed: .added
            case .changed: .changed
            }
        }
        switch item {
        case .object(let kind): return .object(flipped(kind))
        case .row(let row):
            let attributes = row.attributes.map { SchemaChangeRow.Attribute(name: $0.name, before: $0.after, after: $0.before) }
            return .row(SchemaChangeRow(kind: flipped(row.kind), subject: row.subject, attributes: attributes))
        }
    }

    private func match(
        _ change: SchemaStatement.Change, of statement: Statement, with item: Item, in object: SchemaObjectKey
    ) -> Fit? {
        switch change.action {
        case .unread: return .unclear
        case .temporaryCreated: return nil
        default: break
        }
        guard let place = matchTarget(change.target, ranIn: statement.database, with: object) else {
            return matchElsewhere(change, of: statement, with: item, in: object)
        }
        guard let action = matchAction(change.action, with: item) else { return nil }
        var isCertain = change.isCertain && !isHidden(change.target, from: statement)
        if case .row(let row) = item, !Self.confirms(change.written, row) { isCertain = false }
        return isCertain ? min(place, action) : min(.possible, action)
    }

    /// Whether the session had a temporary object of the name by then, which
    /// the server finds before the recorded one. It can be gone again.
    private func isHidden(_ target: SchemaStatement.Target, from statement: Statement) -> Bool {
        guard case .object(let written) = target, written.schema == nil || place.driver == .mysql else { return false }
        return statements.contains { other in
            other.session == statement.session && other.at <= statement.at && other.changes.contains { change in
                guard change.action == .temporaryCreated, case .object(let made) = change.target else { return false }
                return same(made.name, written.name) != nil
            }
        }
    }

    /// What a statement about one object does to another one, which it does
    /// not name. That the server did it is never certain from here.
    private func matchElsewhere(
        _ change: SchemaStatement.Change, of statement: Statement, with item: Item, in object: SchemaObjectKey
    ) -> Fit? {
        guard case .row(let row) = item, case .object(let table) = change.target,
              matchDatabase(table.catalog ?? statement.database) != nil else { return nil }
        if case .foreignKey(let text) = row.subject {
            let target = text.components(separatedBy: " → ").last ?? text
            if case .foreignKeysChecked = change.action {
                let referenced = target.components(separatedBy: " (").first ?? target
                let name = table.schema.map { "\($0).\(table.name)" } ?? table.name
                return mentions([name], in: [referenced]) ? matchForeignKey(text, row, with: change.action) : nil
            }
            return refers([target] + Self.texts(of: row), to: change.action, of: table) ? .possible : nil
        }
        // PostgreSQL and SQLite write the names in a query anew.
        if row.subject == .viewQuery {
            return (isSQLite || place.driver == .postgres) && refers(Self.texts(of: row), to: change.action, of: table) ? .possible : nil
        }
        if object.kind == "table", place.driver == .postgres { return isPassedOn(change.action, row) ? .inherited : nil }
        // Here the columns of a view follow those of the tables it reads,
        // which are not known.
        guard object.kind == "view", isSQLite || place.driver == .mysql else { return nil }
        switch change.action {
        case .created, .dropped, .renamed, .redefined, .columnAdded, .columnDropped, .columnRenamed, .columnAltered: return .unclear
        default: return nil
        }
    }

    /// Whether `action` makes the change of `row` in the tables that inherit
    /// from the one it names. PostgreSQL carries on what is done to a column
    /// and to a check
    /// (https://www.postgresql.org/docs/current/ddl-inherit.html). Which
    /// tables inherit is not recorded.
    private func isPassedOn(_ action: SchemaStatement.Action, _ row: SchemaChangeRow) -> Bool {
        switch (row.subject, action) {
        case (.column, .columnAdded), (.column, .columnDropped), (.column, .columnRenamed), (.column, .columnAltered),
             (.constraint(.check, _), .constraint):
            return matchAction(action, with: .row(row)) != nil
        default: return false
        }
    }

    /// Whether `texts` have the old or the new name of what `action` renames.
    private func refers(_ texts: [String], to action: SchemaStatement.Action, of table: SchemaStatement.Name) -> Bool {
        switch action {
        case .renamed(let new): mentions([table.name, new.name], in: texts)
        case let .columnRenamed(old, new): mentions([table.name], in: texts) && mentions([old, new], in: texts)
        default: false
        }
    }

    private static func texts(of row: SchemaChangeRow) -> [String] {
        var texts: [String] = []
        for attribute in row.attributes {
            if case .text(let before) = attribute.before { texts.append(before) }
            if case .text(let after) = attribute.after { texts.append(after) }
        }
        return texts
    }

    /// Whether one of `names` stands in `texts` whole, not as a part of a
    /// longer name.
    private func mentions(_ names: [String], in texts: [String]) -> Bool {
        let options: String.CompareOptions = place.driver == .postgres ? [] : .caseInsensitive
        func isPart(_ character: Character?) -> Bool {
            guard let character else { return false }
            return character.isLetter || character.isNumber || character == "_" || character == "$"
        }
        func stands(_ name: String, in text: String) -> Bool {
            var rest = text.startIndex..<text.endIndex
            while !name.isEmpty, let found = text.range(of: name, options: options, range: rest) {
                if !isPart(text[..<found.lowerBound].last), !isPart(text[found.upperBound...].first) { return true }
                rest = found.upperBound..<text.endIndex
            }
            return false
        }
        return texts.contains { text in names.contains { stands($0, in: text) } }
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
            guard let place = matchDatabase(database) else { return nil }
            return object.database.flatMap { same(name, $0) }.map { min($0, place) }
        case .anything:
            return .possible
        case .object(let written):
            guard let name = same(written.name, object.name), let place = matchSchema(of: written, ranIn: database, with: object)
            else { return nil }
            return min(name, place)
        }
    }

    private func matchDatabase(_ database: String?) -> Fit? {
        // MySQL has no level above the schema, and SQLite none above the file.
        if isSQLite || place.driver == .mysql { return .exact }
        guard let own = place.database, let database else { return .possible }
        return same(database, own)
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

    private func matchAction(_ action: SchemaStatement.Action, with item: Item) -> Fit? {
        let row: SchemaChangeRow
        switch item {
        case .object(.added): return action == .created || action == .redefined ? .exact : nil
        case .object(.removed):
            switch action {
            case .dropped, .renamed: return .exact
            case .droppedWithDependents: return .possible
            default: return nil
            }
        case .object(.changed): return nil
        case .row(let changed): row = changed
        }
        switch action {
        // What dropped or renamed the object and created another of its name
        // did all of it together, and each can be by another hand.
        case .created, .dropped, .renamed: return .possible
        // The type of a column can also follow the table that a view reads.
        case .redefined: return row.kind == .changed && row.subject != .viewQuery ? .possible : .exact
        case .droppedWithDependents:
            // A default or a generated value can go with what it called.
            let isColumn = if case .column = row.subject { true } else { false }
            return row.kind == .removed || isColumn && row.kind == .changed ? .possible : nil
        default: break
        }
        switch row.subject {
        case .column(let name): return matchColumn(name, row, with: action)
        case .index(let name): return matchIndex(name, row, with: action)
        case .foreignKey(let text): return matchForeignKey(text, row, with: action)
        case let .constraint(part, name): return matchConstraint(part, name, row, with: action)
        case .viewQuery:
            if case .columnRenamed = action { return .possible }
            return nil
        case .columnOrder:
            switch action {
            case .columnAdded, .columnDropped, .columnRenamed, .columnAltered: return .possible
            default: return nil
            }
        case .options, .earlierDefinitionGone, .unspecified: return .possible
        }
    }

    /// Whether the text names `other`; nil where the server chose the name.
    private func fits(_ name: String?, _ other: String) -> Fit? {
        guard let name else { return .possible }
        guard place.driver == .postgres else { return name.caseInsensitiveCompare(other) == .orderedSame ? .exact : nil }
        return name == other ? .exact : nil
    }

    private func matchColumn(_ name: String, _ row: SchemaChangeRow, with action: SchemaStatement.Action) -> Fit? {
        func changes(_ attribute: SchemaChangeRow.Attribute.Name) -> SchemaChangeRow.Attribute? {
            row.attributes.first { $0.name == attribute }
        }
        switch (row.kind, action) {
        case (.added, .columnAdded(let written)), (.removed, .columnDropped(let written)): return fits(written, name)
        case (.added, .columnRenamed(_, to: let written)), (.removed, .columnRenamed(let written, _)): return fits(written, name)
        // Dropped before and added again.
        case (.changed, .columnAdded(let written)): return fits(written, name).map { _ in .possible }
        case let (.changed, .columnRenamed(old, new)): return fits(old, name) ?? fits(new, name) == nil ? nil : .possible
        case let (.changed, .columnAltered(written, change)): return fits(written, name) == nil ? nil : covers(change, row)
        case (.changed, .primaryKeyAdded(let columns)):
            if columns.isEmpty { return changes(.primaryKey) == nil ? nil : .possible }
            guard columns.contains(where: { fits($0, name) != nil }) else { return nil }
            return row.attributes.allSatisfy { $0.name == .primaryKey || $0.name == .nullable } ? .exact : .possible
        case (.changed, .primaryKeyDropped): return changes(.primaryKey) == nil ? nil : .possible
        case (.changed, .constraint(.dropped, _)):
            // A default is a constraint on SQL Server, and NOT NULL is one on
            // PostgreSQL.
            if changes(.primaryKey) != nil { return .possible }
            if place.driver == .sqlserver { return changes(.defaultValue)?.after == SchemaChangeRow.Attribute.Value.none ? .possible : nil }
            return place.driver == .postgres && changes(.nullable)?.after == .flag(true) ? .possible : nil
        default: return nil
        }
    }

    private func matchIndex(_ name: String, _ row: SchemaChangeRow, with action: SchemaStatement.Action) -> Fit? {
        switch (row.kind, action) {
        case (.added, .index(.added, let written)), (.removed, .index(.dropped, let written)): return fits(written, name)
        case (.changed, .index(_, let written)): return fits(written, name).map { _ in .possible }
        case (.removed, .constraint(.dropped, let written)): return fits(written, name)
        // An index goes with its columns.
        case (.removed, .columnDropped), (.changed, .columnDropped): return .possible
        case let (.changed, .columnRenamed(old, new)): return mentions([old, new], in: Self.texts(of: row)) ? .possible : nil
        // MySQL makes an index for a key that has none, and drops it for one
        // that can take its place.
        case (.added, .foreignKeyAdded): return place.driver == .mysql ? .possible : nil
        case (.removed, .index(.added, _)): return place.driver == .mysql ? .unclear : nil
        default: return nil
        }
    }

    private func matchForeignKey(_ text: String, _ row: SchemaChangeRow, with action: SchemaStatement.Action) -> Fit? {
        // Written as `column → table.column`, or whole as
        // `(column, …) → table (column, …)`.
        let source = text.components(separatedBy: " → ").first ?? text
        switch action {
        case .foreignKeyAdded(let columns) where row.kind != .removed:
            guard source.hasPrefix("(") else { return columns.contains { fits($0, source) != nil } ? .exact : nil }
            let own = source.dropFirst().dropLast().components(separatedBy: ", ")
            return own.count == columns.count && zip(columns, own).allSatisfy { fits($0, $1) != nil } ? .exact : nil
        case .constraint(.altered, _): return row.kind == .changed ? .possible : nil
        case .foreignKeysChecked(let isChecked):
            let isIt = row.attributes.contains { $0.name == .rule("enforced") && $0.after == .flag(isChecked) }
            return row.kind == .changed && isIt ? .possible : nil
        case .foreignKeyDropped, .constraint(.dropped, _): return row.kind == .removed ? .possible : nil
        case .columnDropped(let column): return row.kind == .removed && mentions([column], in: [source]) ? .possible : nil
        case let .columnRenamed(old, new): return mentions([old, new], in: [text] + Self.texts(of: row)) ? .possible : nil
        default: return nil
        }
    }

    private func matchConstraint(
        _ part: TableRuleChange.Part, _ name: String, _ row: SchemaChangeRow, with action: SchemaStatement.Action
    ) -> Fit? {
        switch (row.kind, action) {
        case (.added, .primaryKeyAdded), (.changed, .primaryKeyAdded), (.removed, .primaryKeyDropped):
            return part == .primaryKey ? .exact : nil
        case (.added, .constraint(.added, let written)), (.removed, .constraint(.dropped, let written)),
             (.changed, .constraint(.added, let written)): return fits(written, name)
        case (.changed, .constraint(.altered, let written)):
            let isState = row.attributes.allSatisfy { $0.name == .rule("enforced") || $0.name == .rule("validated") }
            return isState ? fits(written, name) : nil
        // On MySQL a unique constraint is dropped as the index it is, and on
        // PostgreSQL it is renamed with it.
        case (.removed, .index(.dropped, let written)) where part != .check:
            return fits(written, name).map { place.driver == .postgres ? .possible : $0 }
        case (.added, .index(.added, let written)) where part != .check:
            return place.driver == .postgres ? fits(written, name).map { _ in .possible } : nil
        case (.removed, .columnDropped), (.changed, .columnDropped): return .possible
        case let (_, .columnRenamed(old, new)): return mentions([old, new], in: Self.texts(of: row)) ? .possible : nil
        // The server can write a cast into the condition.
        case (.changed, .columnAltered(let column, _)): return mentions([column], in: Self.texts(of: row)) ? .possible : nil
        default: return nil
        }
    }

    private func covers(_ change: SchemaStatement.ColumnChange, _ row: SchemaChangeRow) -> Fit? {
        let fits = row.attributes.map { fit(of: $0, with: change) }
        guard fits.contains(where: { $0 != nil }) else { return nil }
        return fits.allSatisfy { $0 == .exact } ? .exact : .possible
    }

    private func fit(of attribute: SchemaChangeRow.Attribute, with change: SchemaStatement.ColumnChange) -> Fit? {
        switch attribute.name {
        case .type:
            guard let written = change.type else { return change.open.contains(.type) ? .possible : nil }
            guard case .text(let after) = attribute.after, DefinitionText.isSameType(written, after) else { return .possible }
            return .exact
        case .nullable:
            if let isNullable = change.isNullable { return attribute.after == .flag(isNullable) ? .exact : nil }
            guard change.open.contains(.nullable) else { return nil }
            // What does not say NOT NULL takes NULL.
            return attribute.after == .flag(true) ? .exact : .possible
        case .defaultValue:
            guard let written = change.defaultValue else {
                guard change.open.contains(.defaultValue) else { return nil }
                return place.driver == .mysql && attribute.after == SchemaChangeRow.Attribute.Value.none ? .exact : .possible
            }
            guard case .text(let after) = attribute.after else { return DefinitionText.isNoValue(written) ? .exact : nil }
            if DefinitionText.isNoValue(written) { return nil }
            return DefinitionText.isSameValue(written, after) ? .exact : .possible
        case .rule: return change.open.contains(.rules) ? .possible : nil
        case .primaryKey, .columns, .unique: return nil
        }
    }
}
