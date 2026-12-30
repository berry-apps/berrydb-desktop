import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// Counts of the rows of one table that somebody asked for.
enum CountedRows {
    /// The last whole count, and after it one that ended early and is newer.
    /// What tells nothing about the table is left out: a sample, and a reading
    /// that found no number.
    static func latest(_ all: [Measurements.Kept], now: Date) -> [Measurements.Kept] {
        let known = all.filter { $0.number.measure == .rows && $0.number.value != nil }
        func last(_ count: Evidence.Count) -> Measurements.Kept? {
            known.filter { $0.number.evidence.count == count }.max { time(of: $0, now) < time(of: $1, now) }
        }
        guard let whole = last(.exact) else { return last(.atLeast).map { [$0] } ?? [] }
        guard let part = last(.atLeast), time(of: part, now) > time(of: whole, now) else { return [whole] }
        return [whole, part]
    }

    private static func time(of kept: Measurements.Kept, _ now: Date) -> Date { kept.number.evidence.readAt(by: now) ?? .distantPast }
}

extension Measurements.Kept {
    /// Whether the table had other columns than `columns` when it was read.
    /// False where nobody can tell.
    func hasChanged(since columns: [ColumnInfo]?) -> Bool {
        guard let columns, let tableMark else { return false }
        return tableMark != Measurements.mark(of: columns)
    }
}

extension ObjectText {
    /// The rows of a table: the last whole count, unless a later one that
    /// ended early has passed more rows. An estimate stands in front of a
    /// number only when that is an "at least" and lower. The others stay on
    /// lines of their own.
    ///
    /// - Parameter known: what the page says without a count.
    /// - Parameter count: the number of rows in `known`, if it has one.
    /// - Parameter columns: the table as it is now, nil when that is not known.
    static func rows(
        _ known: ObjectFact, _ count: Int64?, counted: [Measurements.Kept], columns: [ColumnInfo]?, now: Date
    ) -> ObjectFact {
        guard !counted.isEmpty else { return known }
        typealias Found = (fact: ObjectFact, rows: Int64)
        func time(_ found: Found) -> Date { found.fact.readAt ?? .distantPast }
        var all: [Found] = counted.compactMap { kept in
            kept.number.value.map { (fact: rows(kept, hasChanged: kept.hasChanged(since: columns), now: now), rows: $0) }
        }
        var estimate: Found?
        if known.value != nil, let count {
            // The server can know for certain, as after TRUNCATE.
            let isCount = known.evidence?.count == .exact || known.evidence?.count == .atLeast
            if isCount { all.append((known, count)) } else { estimate = (known, count) }
        }
        let whole = all.filter { $0.fact.evidence?.count == .exact }.max { time($0) < time($1) }
        let part = all.filter { found in
            found.fact.evidence?.count == .atLeast && whole.map { time(found) >= time($0) } ?? true
        }.max { $0.rows < $1.rows }

        var found = [whole, part, estimate].compactMap(\.self)
        // More rows than the first number says are known to be there.
        if found.count > 1, let least = part?.rows {
            if let whole, least > whole.rows { found.swapAt(0, 1) }
            if whole == nil, let estimate, estimate.rows > least { found.swapAt(0, 1) }
        }
        guard var shown = found.first?.fact else { return known }
        shown.action = known.action
        shown.others = found.dropFirst().map { other in
            // The mark beside it opens the rest.
            .init(text: [other.fact.value, other.fact.detail(now: now)].compactMap(\.self).joined(separator: " · "), evidence: other.fact.evidence)
        }
        return shown
    }

    private static func rows(_ kept: Measurements.Kept, hasChanged: Bool, now: Date) -> ObjectFact {
        let value = kept.number.value ?? 0
        let evidence = kept.number.evidence.timed(by: now)
        let isWhole = evidence.count == .exact
        let notes: [String?] = [
            isWhole ? L("Counted") : EvidenceText.reason(of: evidence), evidence.readAt == nil ? L("It is not known when") : nil,
            hasChanged ? L("The columns of the table have changed since") : nil,
            kept.isStored ? nil : L("Not kept"),
        ]
        return ObjectFact(
            kind: .rows, label: L("Rows"), value: isWhole ? value.formatted() : L("At least \(value.formatted())"), mark: evidence.mark,
            note: notes.compactMap(\.self).joined(separator: " · "), readAt: evidence.readAt, evidence: evidence
        )
    }
}
