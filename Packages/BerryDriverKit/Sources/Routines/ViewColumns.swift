/// The column of a table or view that a column of a view comes from.
public struct ViewColumnStep: Codable, Sendable, Hashable {
    /// Without a `catalog`, unless it is in another database than the view.
    public let table: TableRef
    public let column: String

    public init(table: TableRef, column: String) {
        self.table = table
        self.column = column
    }
}

/// Where the columns of one view come from. The server was asked to describe
/// the view, and no statement of it was run.
public struct ViewColumns: Codable, Sendable, Hashable {
    /// What is known about one column.
    public enum Origin: Sendable, Hashable {
        case column(ViewColumnStep)
        /// An expression, a constant or a column of a UNION. The servers
        /// answer the same for all of them, so it is not known which it is.
        case noSingleColumn
        case notKnown(RoutineGap)
    }

    /// Nil for a column that comes from no single one. One that is not a key
    /// here is not known, so read this through `origin(of:)`: the subscript
    /// does not tell the two apart at a glance.
    public var sources: [String: ViewColumnStep?]
    /// Why the source of one column is not known while others are.
    public var unknown: [String: RoutineGap]
    /// `sources` was found in the text of the view and not told by the server.
    public var isFoundInText: Bool
    /// Those of the sources that are foreign tables. A list of the tables and
    /// views of a database can be without them, and they are no views.
    public var foreignTables: Set<TableRef>
    /// Nothing is known of any column. `sources` is empty then.
    public var gap: RoutineGap?

    public init(
        sources: [String: ViewColumnStep?] = [:], unknown: [String: RoutineGap] = [:], isFoundInText: Bool = false,
        foreignTables: Set<TableRef> = [], gap: RoutineGap? = nil
    ) {
        self.sources = sources
        self.unknown = unknown
        self.isFoundInText = isFoundInText
        self.foreignTables = foreignTables
        self.gap = gap
    }

    /// `columns` in the order of the view. Two names that are one `String`,
    /// as two normalization forms of a word are, stay unknown: neither could
    /// be told from the other.
    package init(placed columns: [(name: String, origin: Origin)], isFoundInText: Bool = false, foreignTables: Set<TableRef> = []) {
        self.init(isFoundInText: isFoundInText, foreignTables: foreignTables)
        var seen: Set<String> = []
        for (name, origin) in columns {
            guard seen.insert(name).inserted else {
                sources.removeValue(forKey: name)
                unknown[name] = .notGiven
                continue
            }
            switch origin {
            case .column(let step): sources.updateValue(step, forKey: name)
            case .noSingleColumn: sources.updateValue(nil, forKey: name)
            case .notKnown(let gap): unknown[name] = gap
            }
        }
    }

    public func origin(of column: String) -> Origin {
        if let gap { return .notKnown(gap) }
        guard let known = sources[column] else { return .notKnown(unknown[column] ?? .notGiven) }
        return known.map(Origin.column) ?? .noSingleColumn
    }
}

extension ViewColumns {
    /// Why the server did not answer a question about a view. Nil for an error
    /// that says nothing about the view, such as a lost connection. A cancel is
    /// one too, also where it stands for a limit in time: whoever follows the
    /// views behind this one would wait as long for each of them.
    package static func gap(for error: any Error, driver: DriverID) -> RoutineGap? {
        RoutineGap.lastingReason(for: error, driver: driver)
    }
}

/// An introspector of an engine whose server can tell where the columns of a
/// view come from, or of one that is known not to tell.
public protocol ViewColumnReading: Introspector {
    /// Reads the catalog and lets the server describe the view. The view is
    /// not run and no row is read. What the server refuses or does not tell
    /// is a `gap` of the answer; a lost connection and a cancel are thrown.
    func columns(ofView view: TableRef) async throws -> ViewColumns
}
