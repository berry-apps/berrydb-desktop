import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// One number or word about a table, with where it comes from. Without a
/// value the note says why there is none.
struct ObjectFact: Identifiable, Equatable {
    enum Kind: Hashable { case rows, size, engine, change }
    enum Action { case count, stopCounting }

    let kind: Kind
    let label: String
    var value: String?
    /// Nil for a word that is neither measured nor estimated.
    var mark: EvidenceMark?
    var note: String?
    /// When the value was read.
    var readAt: Date?
    var action: Action?
    /// What the panel of the mark says. Nil where there is no panel.
    var evidence: Evidence?
    /// Behind the mark of a number that is not recorded, where the note alone
    /// leaves the question why.
    var reason: String?

    var id: Kind { kind }

    /// Whether the words are about a number. Otherwise they say why there is
    /// none.
    var tellsOfNumber: Bool { mark == .estimated || mark == .measured }

    /// The note with the time, which is that of the value.
    /// - Parameter shown: the time that stands on the page already, and is not
    ///   said again.
    func detail(now: Date = Date(), besides shown: Date? = nil) -> String? {
        let time = time(now: now, besides: shown)
        let parts = [note, time].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The whole fact for VoiceOver.
    func spoken(now: Date = Date(), besides shown: Date? = nil) -> String {
        let readTime = time(now: now, besides: shown).map { L("Read at \($0)") }
        return label + ": " + [value, note.map(ObjectText.spoken), readTime].compactMap(\.self).joined(separator: ", ")
    }

    /// Two readings of one minute look the same, though the numbers come a
    /// moment after the columns.
    private func time(now: Date, besides shown: Date?) -> String? {
        guard let readAt else { return nil }
        let text = ReadTime.text(readAt, now: now)
        if let shown, ReadTime.text(shown, now: now) == text { return nil }
        return text
    }
}

/// The words of an object tab.
enum ObjectText {
    static let systemImage = "info.circle"

    /// VoiceOver would read the dot between two remarks as a symbol.
    static func spoken(_ text: String) -> String { text.replacingOccurrences(of: " · ", with: ", ") }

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

    /// What the object is and where, below its name: the kind, the schema
    /// and the database. One name is not said twice.
    static func place(of object: SchemaObject, in database: String) -> [String] {
        let schema: String? = object.database == database ? nil : object.database
        let parts: [String?] = [kind(object.kind), schema, database]
        return parts.compactMap(\.self)
    }

    /// Where the object is and what it is called, for the line at the bottom.
    /// The title of a tab is cut when it is long.
    static func path(of object: SchemaObject, in database: String) -> String {
        let schema: String? = object.database == database ? nil : object.database
        let steps: [String?] = [database, schema, object.name]
        return steps.compactMap(\.self).joined(separator: " › ")
    }

    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .binary) }

    // MARK: Facts

    /// SQLite and libSQL keep no estimate, so BerryDB counts there.
    static func countsRows(_ driver: DriverID) -> Bool { driver == .sqlite || driver == .libsql }

    /// Whether the numbers are read without a request. libSQL has only the
    /// count, for which the server reads every row. Turso, which hosts it,
    /// charges by rows read, also for a count
    /// (https://docs.turso.tech/help/usage-and-billing).
    static func countsByItself(_ driver: DriverID) -> Bool { driver != .libsql }

    /// - Parameter holdsUpStatements: whether the rows are counted on the
    ///   connection of the person's statements.
    static func countHelp(on driver: DriverID, holdsUpStatements: Bool = false) -> String {
        if holdsUpStatements { return L("Counts for as long as it takes. Your own statements wait until it ends or is stopped.") }
        return driver == .sqlite
            ? L("Counts for as long as it takes. In a file that is not in write-ahead mode, a change waits for the count, and can fail when that takes more than three seconds.")
            : L("Counts for as long as it takes. The server reads the whole table for this, which can cost money.")
    }

    /// The facts of a table or view, in the order they are shown. Each has
    /// its place before its value is there, so that nothing moves when it
    /// comes.
    static func facts(
        of object: SchemaObject, on driver: DriverID, _ stats: ObjectReading<TableStats>, isRead: Bool,
        uncounted: Evidence.Reason? = nil, passed: ObjectTabState.PassedRows? = nil
    ) -> [ObjectFact] {
        var facts = [rows(of: object, on: driver, stats, isRead: isRead, uncounted: uncounted, passed: passed)]
        guard isRead else { return facts }
        let missing = reasonForNoNumbers(on: driver, stats, uncounted: uncounted, passed: passed)
        // libSQL never gives one. A view takes no room, and one that is
        // stored says so with its size.
        let hasSize = driver != .libsql && (object.kind == .table || (stats.value?.sizeBytes ?? 0) > 0)
        if hasSize { facts.append(size(on: driver, stats, missing)) }
        if driver == .mysql, object.kind == .table {
            var fact = ObjectFact(kind: .engine, label: L("Engine"), value: stats.value?.engine)
            if let read = stats.value {
                if read.engine == nil { fact.note = L("Not given") }
                if read.engineSupportsTransactions == false { fact.note = L("Cannot undo changes") }
            } else {
                fact.note = missing
            }
            facts.append(fact)
        }
        return facts
    }

    /// What stands in place of a number that was not read. Why it is so
    /// stands with the rows.
    private static func reasonForNoNumbers(
        on driver: DriverID, _ stats: ObjectReading<TableStats>, uncounted: Evidence.Reason?, passed: ObjectTabState.PassedRows?
    ) -> String {
        if stats.isReading { return L("Reading…") }
        if passed?.isComplete == true { return L("Not read") }
        if countsRows(driver), uncounted != nil || stats.failure == nil { return L("Read when the rows are counted") }
        return L("Not read")
    }

    private static func rows(
        of object: SchemaObject, on driver: DriverID, _ stats: ObjectReading<TableStats>, isRead: Bool,
        uncounted: Evidence.Reason?, passed: ObjectTabState.PassedRows?
    ) -> ObjectFact {
        guard isRead else { return rows(unknown: .runsView) }
        let isCounted = countsRows(driver)
        let action: ObjectFact.Action? = isCounted ? (stats.isReading ? .stopCounting : .count) : nil
        guard let read = stats.value else {
            if stats.isReading {
                return ObjectFact(kind: .rows, label: L("Rows"), note: isCounted ? L("Counting…") : L("Reading…"), action: action)
            }
            // A count that was stopped is newer than an error before it.
            if uncounted == nil, let failure = stats.failure { return rows(unknown: .failed(failure.message), action: action) }
            guard let uncounted, let passed else { return rows(unknown: uncounted, action: action) }
            if passed.isComplete {
                let evidence = Evidence(count: .exact, source: .query, readAt: passed.readAt, rowsRead: passed.count)
                return rows(evidence, passed.count.formatted(), L("Counted"), action: action)
            }
            let evidence = Evidence(count: .atLeast, source: .query, readAt: passed.readAt, rowsRead: passed.count, reason: uncounted)
            return rows(evidence, L("At least \(passed.count.formatted())"), EvidenceText.reason(of: evidence), action: action)
        }
        guard let count = read.estimatedRowCount else {
            return rows(unknown: reasonForNoRows(of: object, on: driver, read), action: action)
        }
        var evidence = read.rowEvidence
        evidence.readAt = stats.readAt
        let note = if evidence.source == .emptyStorage {
            L("No data is stored")
        } else if evidence.source == .tableCount {
            L("A count that the table keeps")
        } else if evidence.count == .exact {
            L("Counted")
        } else if let partitions = read.partitionCount {
            L("Estimate for all partitions (\(partitions.formatted()))")
        } else {
            driver == .dynamodb ? L("Estimate, up to six hours old") : L("Estimate of the database")
        }
        return rows(evidence, count.formatted(), note, action: action)
    }

    /// Why the database answered without a number of rows.
    static func reasonForNoRows(of object: SchemaObject, on driver: DriverID, _ stats: TableStats) -> Evidence.Reason {
        if let reason = stats.rowEvidence.reason { return reason }
        // One that takes room is stored and holds rows.
        if object.kind == .view, (stats.sizeBytes ?? 0) == 0 { return .viewHoldsNoRows }
        return driver == .postgres ? .noStatistics : .notGiven
    }

    private static func rows(_ evidence: Evidence, _ value: String?, _ note: String, action: ObjectFact.Action?) -> ObjectFact {
        ObjectFact(
            kind: .rows, label: L("Rows"), value: value, mark: evidence.mark, note: note, readAt: evidence.readAt, action: action,
            evidence: EvidenceText.hasPanel(evidence) ? evidence : nil
        )
    }

    private static func rows(unknown reason: Evidence.Reason?, action: ObjectFact.Action? = nil) -> ObjectFact {
        let evidence = Evidence(count: .notCounted, reason: reason)
        return rows(evidence, nil, EvidenceText.reason(of: evidence), action: action)
    }

    private static func size(on driver: DriverID, _ stats: ObjectReading<TableStats>, _ missing: String) -> ObjectFact {
        var fact = ObjectFact(kind: .size, label: L("Size"))
        guard let read = stats.value else {
            fact.mark = stats.isReading ? nil : .notChecked
            fact.note = missing
            return fact
        }
        guard let bytes = read.sizeBytes else {
            fact.mark = .notChecked
            // The reason stands with the rows.
            fact.note = read.rowEvidence.reason == nil ? FindingWords.reason(.notGiven) : L("Not read")
            return fact
        }
        fact.value = Self.bytes(bytes)
        fact.readAt = stats.readAt
        let (note, isMeasured) = sizeNote(on: driver, partitions: read.partitionCount)
        fact.note = note
        let evidence = sizeEvidence(isMeasured: isMeasured, besides: read.rowEvidence, readAt: stats.readAt)
        fact.mark = evidence.mark
        fact.evidence = evidence
        return fact
    }

    /// How the size of a table is known, and what it takes in.
    static func sizeNote(on driver: DriverID, partitions: Int64? = nil) -> (words: String, isMeasured: Bool) {
        switch driver {
        case .postgres, .sqlserver:
            let ofAll = partitions.map { L("Measured, with its indexes, all partitions (\($0.formatted()))") }
            return (ofAll ?? L("Measured, with its indexes"), true)
        case .mysql: return (L("Estimate, with its indexes"), false)
        case .sqlite: return (L("Measured, without its indexes"), true)
        default: return (L("Estimate of the database"), false)
        }
    }

    /// An estimate comes with that of the rows, from the same statistics: MySQL
    /// keeps both for a day and refreshes both with ANALYZE TABLE
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-tables-table.html),
    /// and DynamoDB updates both about every six hours
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_TableDescription.html).
    static func sizeEvidence(isMeasured: Bool, besides rows: Evidence, readAt: Date?) -> Evidence {
        guard !isMeasured else { return Evidence(count: .exact, source: .storedSize(nil), readAt: readAt) }
        let age: Evidence.Age = if case .statistics(let age)? = rows.source { age } else { .notGiven }
        return Evidence(
            count: .estimate, source: .storedSize(age), readAt: readAt, isKeptForADay: rows.isKeptForADay, refreshCommand: rows.refreshCommand
        )
    }

    static func hasComments(_ driver: DriverID) -> Bool {
        switch driver {
        case .postgres, .mysql, .sqlserver: true
        default: false
        }
    }

    /// Whether a comment can be written there, as far as that is known before
    /// the server is asked.
    static func takesComment(_ object: SchemaObject, column: String?, on driver: DriverID) -> Bool {
        object.kind.isRelational && column != "" && CommentEdit(object, column: column).obstacle(on: driver) == nil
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

    /// With a mark in place of the columns that the server does not list.
    static func columns(_ names: [String], of key: ForeignKeyConstraint) -> String { columns(names + (key.isWhole ? [] : ["…"])) }

    static func hiddenKeyColumns() -> String { L("“…” stands for columns of a key that this account cannot see.") }

    /// The columns a key refers to. One the server does not name is left out.
    static func referenced(by key: ForeignKeyConstraint) -> String? {
        let names = key.pairs.compactMap(\.referencedColumn)
        return names.count == key.pairs.count ? columns(names, of: key) : nil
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

    /// DynamoDB describes only the attributes that a key or an index uses.
    func title(on driver: DriverID) -> String {
        switch self {
        case .columns: driver == .dynamodb ? L("Key Attributes") : L("Columns")
        case .indexes: L("Indexes")
        case .foreignKeys: L("Foreign Keys")
        case .referencedBy: L("Referenced By")
        }
    }
}
