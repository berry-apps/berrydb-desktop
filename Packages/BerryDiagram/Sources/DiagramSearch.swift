import BerryDriverKit
import Foundation

/// Finds tables and columns by a part of their names. It is made once for
/// what is searched, and each search reads only the folded names, so it can
/// run for every key that is typed.
public struct DiagramSearch: Sendable {
    public struct Match: Sendable, Hashable {
        public let table: DiagramNodeID
        /// Nil when the name of the table matches.
        public let column: String?

        public init(table: DiagramNodeID, column: String? = nil) {
            self.table = table
            self.column = column
        }
    }

    private struct Name: Sendable {
        let match: Match
        let text: SearchText
        /// With what it belongs to, for a search with a dot.
        let path: SearchText
    }

    private let names: [Name]

    public init(_ tables: [DiagramTable]) {
        names = tables.flatMap { table in
            let name = SearchText(table.ref.name)
            let path = table.ref.database.map { SearchText(name, of: SearchText($0)) } ?? name
            return [Name(match: Match(table: table.id), text: name, path: path)] + table.columns.map { column in
                let text = SearchText(column.name)
                return Name(match: Match(table: table.id, column: column.name), text: text, path: SearchText(text, of: name))
            }
        }
    }

    /// Of tables whose columns are not known.
    public init(_ tables: [TableRef]) {
        self.init(tables.map { DiagramTable(id: DiagramNodeID($0), ref: $0, state: .loaded) })
    }

    /// Names with the letters that were typed come first, before those that
    /// have them with other accents. Within both, names that are what was typed
    /// come first, then those that start with it, and tables before columns.
    /// The order is else that of the tables.
    /// - Throws: `CancellationError` when nobody waits for the answer.
    public func matches(for typed: String, limit: Int = .max) throws -> (found: [Match], total: Int) {
        let text = SearchText(typed.trimmingCharacters(in: .whitespaces))
        guard !text.folded.isEmpty else { return ([], 0) }
        let hasPath = text.folded.contains(".")
        var ranked = [[Match]](repeating: [], count: 12)
        for (index, name) in names.enumerated() {
            if index.isMultiple(of: 1024) { try Task.checkCancellation() }
            let searched = hasPath ? name.path : name.text
            guard let likeness = searched.likeness(to: text) else { continue }
            let closeness = searched.folded == text.folded ? 0 : searched.folded.hasPrefix(text.folded) ? 1 : 2
            ranked[likeness.rawValue * 6 + closeness * 2 + (name.match.column == nil ? 0 : 1)].append(name.match)
        }
        let all = ranked.joined()
        return (Array(all.prefix(limit)), all.count)
    }
}
