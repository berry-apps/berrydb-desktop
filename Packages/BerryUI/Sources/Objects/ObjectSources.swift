import BerryDriverKit
import BerryGraph

/// Where the columns of a view come from, as its page shows it.
struct ObjectSources: Sendable, Equatable {
    /// Why no other view is asked any more.
    enum End: Sendable, Equatable {
        /// None is left that can be asked, or the time for them is over.
        case done
        /// Opening the page asks for its view, and nobody asked for others.
        case production
        /// The view that was asked last, and why it did not answer.
        case failed(TableRef, reason: String)
    }

    let columns: ViewColumns
    /// Of the columns that come from a single one.
    let paths: [String: ViewColumnPath]
    /// Nil while other views are still asked.
    var end: End?

    init(_ found: ViewColumnPaths, end: End? = nil) {
        columns = found.columns
        paths = Dictionary(uniqueKeysWithValues: found.columns.sources.keys.compactMap { name in found.path(of: name).map { (name, $0) } })
        self.end = end
    }
}

/// The words about them.
enum ViewColumnText {
    struct Note: Equatable {
        let mark: EvidenceMark
        let text: String
    }

    /// Whether the server of an engine can tell a source at all. A column for
    /// them would stay empty on the others.
    static func canTell(_ driver: DriverID) -> Bool { driver != .libsql }

    /// Nil where nothing is known of any column, which a note says once.
    static func source(of column: String, in sources: ObjectSources, besides object: SchemaObject) -> String? {
        if sources.columns.gap != nil { return nil }
        if let path = sources.paths[column] { return text(of: path, besides: object) }
        return sources.columns.origin(of: column) == .noSingleColumn ? L("Computed, or from several columns") : L("Not checked")
    }

    /// The farthest column that is known, and the views on the way there.
    static func text(of path: ViewColumnPath, besides object: SchemaObject) -> String? {
        guard let last = path.steps.last else { return nil }
        let source = name(of: last.table, besides: object) + "." + last.column
        let views = path.steps.dropLast().map { name(of: $0.table, besides: object) }
        return views.isEmpty ? source : L("\(source) through \(views.joined(separator: ", "))")
    }

    private static func name(of table: TableRef, besides object: SchemaObject) -> String {
        guard let catalog = table.catalog else { return ObjectText.name(of: table, besides: object) }
        return [catalog, table.database, table.name].compactMap(\.self).joined(separator: ".")
    }

    /// What cannot be seen from the sources alone.
    /// - Parameter isComplete: false while other views are still asked, whose
    ///   answers are not missing yet.
    static func notes(
        on sources: ObjectSources, _ driver: DriverID, besides object: SchemaObject, isComplete: Bool = true
    ) -> [Note] {
        let columns = sources.columns
        if let gap = columns.gap { return [notRead(reason(gap, on: driver))] }
        let own = Set(columns.unknown.values).map { L("Sources of some columns not checked: \(reason($0, on: driver))") }
        // Each with the name of its view, which is not the one of the page.
        var behind: Set<String> = [], isCut = false
        for path in sources.paths.values {
            guard let gap = path.gap, let view = path.steps.last?.table else { continue }
            let known: String? = if gap != .notReadYet {
                reason(gap, on: driver)
            } else if case .failed(let asked, let reason)? = sources.end, asked == view {
                reason
            } else {
                nil
            }
            if let known {
                behind.insert(L("What is behind \(name(of: view, besides: object)) was not checked: \(known)"))
            } else {
                isCut = isComplete
            }
        }
        var notes = (own.sorted() + behind.sorted()).map { Note(mark: .notChecked, text: $0) }
        if isCut {
            let text = sources.end == .production
                ? L("Some sources can be views themselves. What is behind them was not checked, because the connection is labelled Production.")
                : L("Some sources can be views themselves. What is behind them was not checked.")
            notes.append(Note(mark: .notChecked, text: text))
        }
        if columns.isFoundInText, let name = columns.sources.keys.first {
            let mark = columns.evidence(of: name, readAt: nil).mark
            notes.append(Note(mark: mark, text: L("The view combines several queries, as its text shows.")))
        }
        return notes
    }

    static func notRead(_ reason: String) -> Note { Note(mark: .notChecked, text: L("Sources of the columns not checked: \(reason)")) }

    static var noConnectionOfItsOwn: String { L("BerryDB could not open a second connection.") }

    /// The columns were read again without a click, and the sources were not.
    static var notReadAgain: String { L("The sources of the columns were not read again, because the connection is labelled Production.") }

    static func reason(_ gap: RoutineGap, on driver: DriverID) -> String {
        switch gap {
        // They describe a view with the rights of the account, and do not say
        // of which object they refused it. PostgreSQL reads its catalog
        // instead. A right that is named is the one to ask for.
        case .missingRight(nil) where driver == .mysql || driver == .sqlserver: L("The account may not read the view or a table behind it.")
        case .notGiven where driver == .libsql: L("The server does not tell where a column comes from.")
        case .notGiven: L("The database did not give it.")
        case .columnsNotResolved: L("It is not certain which table the column comes from.")
        case .notSupported: L("BerryDB cannot read the sources from this server.")
        default: RoutineWords.reason(gap)
        }
    }
}
