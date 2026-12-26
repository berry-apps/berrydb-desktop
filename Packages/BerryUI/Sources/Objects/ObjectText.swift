import BerryCore
import BerryDriverKit
import Foundation

/// One number or word about a table, with where it comes from. Without a
/// value the note says why there is none.
struct ObjectFact: Identifiable, Equatable {
    enum Kind: Hashable { case rows, size, engine, comment }

    let kind: Kind
    let label: String
    var value: String?
    /// Nil for a word that is neither measured nor estimated.
    var mark: EvidenceMark?
    var note: String?

    var id: Kind { kind }

    /// The whole fact for VoiceOver.
    var spoken: String {
        label + ": " + [value, note].compactMap(\.self).joined(separator: ", ")
    }
}

/// The words of an object tab.
enum ObjectText {
    static let systemImage = "info.circle"

    static func kind(_ kind: SchemaObjectKind) -> String {
        switch kind {
        case .table: L("Table")
        case .view: L("View")
        case .function: L("Function")
        case .procedure: L("Procedure")
        case .trigger: L("Trigger")
        case .index: L("Index")
        }
    }

    /// What the object is and where: "Table in schema public of database shop".
    static func headline(of object: SchemaObject, in database: String, driver: DriverID) -> String {
        let noun = Self.kind(object.kind)
        switch driver {
        case .postgres, .sqlserver:
            guard let schema = object.database else { return L("\(noun) in database \(database)") }
            return L("\(noun) in schema \(schema) of database \(database)")
        case .mysql:
            return L("\(noun) in database \(database)")
        default:
            return L("\(noun) in \(database)")
        }
    }

    /// Where the object is and what it is called, for the line at the bottom.
    /// The title of a tab is cut when it is long.
    static func path(of object: SchemaObject, in database: String) -> String {
        let schema: String? = object.database == database ? nil : object.database
        let steps: [String?] = [database, schema, object.name]
        return steps.compactMap(\.self).joined(separator: " › ")
    }

    // MARK: Facts

    /// SQLite and libSQL keep no estimate, so BerryDB counts there.
    static func countsRows(_ driver: DriverID) -> Bool { driver == .sqlite || driver == .libsql }

    /// The facts of a table or view, in the order they are shown.
    static func facts(of object: SchemaObject, on driver: DriverID, _ stats: ObjectReading<TableStats>, isRead: Bool) -> [ObjectFact] {
        var facts = [rows(of: object, on: driver, stats, isRead: isRead)]
        guard isRead, let read = stats.value else { return facts }
        if let room = Self.size(of: object, on: driver, read) { facts.append(room) }
        if driver == .mysql, let engine = read.engine {
            let note: String? = read.engineSupportsTransactions == false ? L("Cannot undo changes") : nil
            facts.append(ObjectFact(kind: .engine, label: L("Engine"), value: engine, note: note))
        }
        if hasComments(driver), Self.comment(of: object, on: driver, read) == nil {
            facts.append(ObjectFact(kind: .comment, label: L("Comment"), note: L("None")))
        }
        return facts
    }

    private static func rows(
        of object: SchemaObject, on driver: DriverID, _ stats: ObjectReading<TableStats>, isRead: Bool
    ) -> ObjectFact {
        var fact = ObjectFact(kind: .rows, label: L("Rows"))
        guard isRead else {
            fact.mark = .notChecked
            fact.note = L("Not counted, because that would run the view")
            return fact
        }
        guard let read = stats.value else {
            if let failure = stats.failure {
                fact.mark = .notChecked
                fact.note = L("Not read: \(failure.message)")
            } else {
                fact.note = countsRows(driver) ? L("Counting…") : L("Reading…")
            }
            return fact
        }
        guard let count = read.estimatedRowCount else {
            fact.mark = .notChecked
            fact.note = object.kind == .view
                ? L("A view holds no rows of its own") : L("The database gives no number")
            return fact
        }
        fact.value = count.formatted()
        if countsRows(driver) {
            fact.mark = .measured
            fact.note = L("Counted")
        } else {
            fact.mark = .estimated
            fact.note = driver == .dynamodb ? L("Estimate, up to six hours old") : L("Estimate of the database")
        }
        return fact
    }

    /// Nil for a view that takes no room.
    private static func size(of object: SchemaObject, on driver: DriverID, _ stats: TableStats) -> ObjectFact? {
        if object.kind == .view, (stats.sizeBytes ?? 0) == 0 { return nil }
        var fact = ObjectFact(kind: .size, label: L("Size"))
        guard let bytes = stats.sizeBytes else {
            fact.mark = .notChecked
            fact.note = L("The database gives no number")
            return fact
        }
        fact.value = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
        switch driver {
        case .postgres, .sqlserver:
            (fact.mark, fact.note) = (.measured, L("With its indexes"))
        case .mysql:
            (fact.mark, fact.note) = (.estimated, L("Estimate, with its indexes"))
        case .sqlite:
            (fact.mark, fact.note) = (.measured, L("Without its indexes"))
        default:
            (fact.mark, fact.note) = (.estimated, L("Estimate of the database"))
        }
        return fact
    }

    private static func hasComments(_ driver: DriverID) -> Bool {
        switch driver {
        case .postgres, .mysql, .sqlserver: true
        default: false
        }
    }

    /// What somebody wrote about the object. MySQL and MariaDB answer VIEW
    /// for every view, which nobody wrote.
    static func comment(of object: SchemaObject, on driver: DriverID, _ stats: TableStats?) -> String? {
        guard let comment = stats?.comment, !comment.isEmpty else { return nil }
        if driver == .mysql, object.kind == .view, comment == "VIEW" { return nil }
        return comment
    }

    // MARK: Columns and keys

    /// What a column is part of, in words.
    static func role(of column: ColumnInfo, in detail: TableDetail, keys: ObjectKeys?) -> String? {
        let isForeign: Bool
        if let keys {
            isForeign = keys.outgoing.contains { key in key.pairs.contains { $0.column == column.name } }
        } else {
            isForeign = detail.foreignKeys.contains { $0.column == column.name }
        }
        if column.isPrimaryKey { return isForeign ? L("Primary and foreign key") : L("Primary key") }
        return isForeign ? L("Foreign key") : nil
    }

    static func nullability(_ column: ColumnInfo) -> String { column.isNullable ? "NULL" : "NOT NULL" }

    /// The table at the other end of a key, with its schema when that is
    /// another one than the object's.
    static func name(of table: TableRef, besides object: SchemaObject) -> String {
        guard let schema = table.database, schema != object.database else { return table.name }
        return schema + "." + table.name
    }

    static func columns(_ names: [String]) -> String { "(" + names.joined(separator: ", ") + ")" }

    /// The columns a key refers to. One the server does not name is left out.
    static func referenced(by key: ForeignKeyConstraint) -> String? {
        let names = key.pairs.compactMap(\.referencedColumn)
        return names.count == key.pairs.count ? columns(names) : nil
    }

    /// The name of a key, what it does when the other row goes, and what
    /// makes it weaker than a key usually is. NO ACTION is what every key
    /// does that says nothing else.
    static func rules(of key: ForeignKeyConstraint) -> String {
        var parts: [String] = []
        if let name = key.name { parts.append(name) }
        if let action = key.onDelete, action != .noAction { parts.append("ON DELETE " + action.rawValue) }
        if let action = key.onUpdate, action != .noAction { parts.append("ON UPDATE " + action.rawValue) }
        if key.isEnforced == false { parts.append(L("Not enforced")) }
        if key.isValidated == false { parts.append(L("Existing rows not checked")) }
        return parts.joined(separator: " · ")
    }

    /// What stands in place of a list without entries.
    static func empty(_ part: ObjectPart) -> String {
        switch part {
        case .columns: L("No columns.")
        case .indexes: L("No indexes.")
        case .foreignKeys: L("Refers to no other table.")
        case .referencedBy: L("No table refers to this one.")
        }
    }

    // MARK: Notices

    static func gone(_ object: SchemaObject) -> String { L("“\(object.name)” is gone") }

    static func goneReason(keepsContent: Bool) -> String {
        keepsContent
            ? L("The database does not list it any more: it was dropped or renamed. What is shown was read before.")
            : L("The database does not list it any more: it was dropped or renamed.")
    }

    /// Why the tab does not read the object by itself now.
    static func reason(for waiting: ObjectTabState.Waiting, keepsContent: Bool) -> String {
        let reason = switch waiting {
        case .changed: L("A transaction is open and may have changed this. It is read again when the transaction ends.")
        case .unseen: L("This could not be read from outside the open transaction. It is read again when the transaction ends.")
        case .noConnection: L("A transaction is open on the only connection to this database. This is read when the transaction ends.")
        }
        return keepsContent ? reason + " " + L("What is shown was read before.") : reason
    }

    static func openTransaction(isIncluded: Bool) -> String {
        isIncluded ? L("With the changes of the open transaction") : L("Without the changes of the open transaction")
    }

    static func notReadAgain(_ failure: QueryFailure) -> String {
        failure.isConnectionLost
            ? L("The connection to the server was lost. What is shown was read before.")
            : L("Could not be read again: \(failure.message)")
    }

    static func lines(_ count: Int) -> String { count == 1 ? L("1 line") : L("\(count.formatted()) lines") }
}

/// A list on the page of a table. Another one, for example of checks, takes
/// a case here and its rows in the view.
enum ObjectPart: CaseIterable, Identifiable {
    case columns, indexes, foreignKeys, referencedBy

    var id: Self { self }

    var title: String {
        switch self {
        case .columns: L("Columns")
        case .indexes: L("Indexes")
        case .foreignKeys: L("Foreign Keys")
        case .referencedBy: L("Referenced By")
        }
    }
}
