import BerryDriverKit

/// Finds indexes whose lookups another index of the same table does as well.
enum IndexOverlap {
    /// Each index at most once, with the one that does its work too. That one
    /// is not repeated itself, so it stays when all the others go.
    static func repeated(in rules: TableRules) -> [(index: TableRules.Index, by: TableRules.Index, isSame: Bool)] {
        let indexes = rules.indexes.filter(isComparable).sorted { $0.name < $1.name }
        guard indexes.count > 1 else { return [] }
        var repeated: [(index: TableRules.Index, others: [TableRules.Index])] = []
        for (place, index) in indexes.enumerated() where !IndexAdvisor.hasDuty(index, in: rules) {
            let others = indexes.enumerated().filter { $0.offset != place && covers($0.element, index) }
            // Of several that do the same, the first by name stays, unless a
            // constraint keeps another one.
            let isRepeated = others.contains { other in
                !covers(index, other.element) || IndexAdvisor.hasDuty(other.element, in: rules) || other.offset < place
            }
            if isRepeated { repeated.append((index, others.map(\.element))) }
        }
        let names = Set(repeated.map(\.index.name))
        return repeated.compactMap { index, others in
            let by = others.filter { !names.contains($0.name) }.min { one, other in
                let (first, second) = (isSame(one, index), isSame(other, index))
                return first == second ? (one.parts.count, one.name) < (other.parts.count, other.name) : first
            }
            return by.map { (index, $0, isSame($0, index)) }
        }
    }

    /// The rules hold the whole definition of these kinds. A full-text index
    /// has a parser and a GiST index has parameters that they leave out, and
    /// a columnstore index does another work than one for lookups.
    private static func isComparable(_ index: TableRules.Index) -> Bool {
        let isKnownKind = isOrdered(index) || ["HASH", "NONCLUSTERED HASH", "GIN"].contains(index.method?.uppercased())
        return isKnownKind && index.isValid != false && index.unknown == nil
            && !index.parts.isEmpty && !index.parts.contains { $0.text.isEmpty }
    }

    /// Whether its entries have an order, so that the first columns alone lead
    /// to their rows
    /// (https://www.postgresql.org/docs/current/indexes-multicolumn.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/multiple-column-indexes.html,
    /// https://www.sqlite.org/queryplanner.html). SQLite has only this kind
    /// and names none.
    private static func isOrdered(_ index: TableRules.Index) -> Bool {
        index.method.map { ["BTREE", "NONCLUSTERED"].contains($0.uppercased()) } ?? true
    }

    /// Whether `other` does all that `index` does.
    private static func covers(_ other: TableRules.Index, _ index: TableRules.Index) -> Bool {
        guard other.method?.uppercased() == index.method?.uppercased(), other.filter == index.filter else { return false }
        // Only one over the same columns keeps the same values unique, and a
        // property can say which values count as equal.
        if index.isUnique { return other.isUnique && isSame(other, index) && other.properties == index.properties }
        let begins = isOrdered(index) ? other.parts.starts(with: index.parts) : other.parts == index.parts
        let held = Set(other.included ?? []).union(other.parts.filter { $0.isExpression != true }.map(\.text))
        return begins && held.isSuperset(of: index.included ?? [])
    }

    private static func isSame(_ one: TableRules.Index, _ other: TableRules.Index) -> Bool {
        one.parts == other.parts && Set(one.included ?? []) == Set(other.included ?? [])
    }
}
