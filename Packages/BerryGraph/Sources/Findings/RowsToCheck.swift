import BerryDriverKit
import BerryStore

/// The relationships whose rows only a reading can tell about: foreign keys
/// that the server does not keep or does not say to have checked, what a person
/// confirmed without one, and a key of which rows without a match were counted
/// before a table changed. One with a finding about its rows is not among them.
package struct RowsToCheck: Sendable {
    package struct Item: Sendable, Equatable {
        /// In the spelling of the schema.
        package let subject: RelationshipSubject
        /// Where its foreign key stands, which can be the place of another key
        /// too, see `isOfUnnamedConstraint`. Nil where none declares it.
        package let key: SchemaAnnotation.Place?
        /// Why the server does not vouch for its rows.
        package let declaration: RelationshipCheck.Declaration
        /// Of its table, by the estimate of the server. Nil when it is not
        /// known.
        package let tableRows: Int64?

        package init(
            _ subject: RelationshipSubject, key: SchemaAnnotation.Place? = nil, declaration: RelationshipCheck.Declaration = .notDeclared,
            tableRows: Int64? = nil
        ) {
            (self.subject, self.key, self.declaration, self.tableRows) = (subject, key, declaration, tableRows)
        }
    }

    /// Those that were never counted first, then those that were counted before
    /// one of their tables changed. Among equals small tables come first.
    package let items: [Item]
    /// How many of them nobody has counted.
    package let neverCounted: Int

    package init(items: [Item] = [], neverCounted: Int = 0) { (self.items, self.neverCounted) = (items, neverCounted) }

    init(_ ranked: [Ranked]) { self.init(items: ranked.map(\.item), neverCounted: ranked.count { !$0.isCounted }) }

    /// How far the rows of one were counted.
    enum Stage: Int, Sendable {
        case never
        /// Not in the tables as they are now, as far as that is known.
        case outdated
        case counted
    }

    /// An item with what its place goes by.
    struct Ranked: Sendable {
        let item: Item
        let isCounted: Bool
        /// MySQL and MariaDB keep a foreign key and do not say whether every
        /// row was checked. Rows that were added while `foreign_key_checks` was
        /// off were not
        /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_foreign_key_checks),
        /// which is rare, so those keys come last.
        private let isRare: Bool
        private let stage: Stage
        private let tableRows: Int64
        private let name: String

        /// - Parameters:
        ///   - isCounted: whether there is any count, also an outdated one.
        ///   - stage: where it stands. A count that has just ended does not move
        ///     it.
        init(_ item: Item, isRare: Bool = false, isCounted: Bool, stage: Stage) {
            (self.item, self.isRare, self.isCounted, self.stage) = (item, isRare, isCounted, stage)
            // A table of an unknown size does not count as a small one.
            tableRows = item.tableRows ?? .max
            name = ([item.subject.table.name, item.subject.table.database ?? ""] + item.subject.columns).joined(separator: " ")
        }

        static func isBefore(_ one: Ranked, _ other: Ranked) -> Bool {
            func groups(_ ranked: Ranked) -> (Int, Int) { (ranked.isRare ? 1 : 0, ranked.stage.rawValue) }
            let (first, second) = (groups(one), groups(other))
            if first != second { return first < second }
            return (one.tableRows, one.name) < (other.tableRows, other.name)
        }
    }
}
