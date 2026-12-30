import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// A relationship whose rows were read before, with the numbers that the store
/// has of it.
public struct KeptRelationship: Sendable, Equatable {
    public let subject: RelationshipSubject
    /// One for each reading, of the whole table or of a part of it.
    public let checks: [RelationshipCheck]
    /// What the two tables are like now.
    public let marks: RelationshipCheck.Marks?

    /// Whether `check` counted the rows of the two tables as they are now, by
    /// the names and types of their columns and their primary keys. False after
    /// one of them has changed, and nil where nobody can tell.
    public func isCurrent(_ check: RelationshipCheck) -> Bool? {
        guard let marks, let then = check.marks else { return nil }
        guard marks.change(since: then) == nil else { return false }
        return [marks.own, marks.target, then.own, then.target].contains(nil) ? nil : true
    }

    /// Those of the tables as they are now.
    var current: [RelationshipCheck] { checks.filter { isCurrent($0) == true } }

    /// One of `current`, and an earlier one only where there is none.
    var shown: RelationshipCheck? {
        let current = current
        return RelationshipCheck.shown(of: current.isEmpty ? checks : current)
    }
}

extension Measurements {
    /// Every relationship whose rows were read and whose tables `schema` has, in
    /// one read of the store.
    ///
    /// - Parameter schema: asked for only when there are such numbers, since it
    ///   can take long to read.
    public func relationships(in schema: @autoclosure () throws -> SchemaSnapshot) throws -> [KeptRelationship] {
        try Self.relationships(of: keptOfRelationships(), in: AnnotatedSchema(schema()))
    }

    /// The same of numbers that were read before, as from `all()`.
    static func relationships(
        of kept: [TableRef: [Kept]], in schema: @autoclosure () throws -> AnnotatedSchema
    ) rethrows -> [KeptRelationship] {
        let asked = kept.flatMap { table, numbers in Set(numbers.compactMap(\.number.measure.parentKey)).map { (table: table, key: $0) } }
        guard !asked.isEmpty else { return [] }
        let read = try schema()
        return asked.compactMap { table, key -> KeptRelationship? in
            let subject = RelationshipSubject(key, of: table), rows = RelationshipRows(subject.key, in: read), numbers = kept[table] ?? []
            guard let marks = rows.marks else { return nil }
            let checks = numbers.filter { $0.number.measure.parentKey == key }.compactMap { rows.check($0, among: numbers) }
            return checks.isEmpty ? nil : KeptRelationship(subject: subject, checks: checks, marks: marks)
        }
    }
}

extension RelationshipRows {
    /// What the reading that gave `found` said. Of the other numbers it takes
    /// those of the same reading alone: a later one can have left its own for
    /// the table or for a column. How many rows were read stands beside each.
    fileprivate func check(_ found: Measurements.Kept, among kept: [Measurements.Kept]) -> RelationshipCheck? {
        let evidence = found.number.evidence
        guard found.number.value != nil, let readAt = evidence.readAt, let rows = evidence.rowsRead else { return nil }
        let own = kept.map(\.number).filter { number in
            let isAsked = number.measure != .rows && (number.measure.parentKey == nil || number.measure == found.number.measure)
            return isAsked && number.evidence.readAt == readAt && number.evidence.rowsRead == rows
        }
        let counted = ReadingResult.Number(measure: .rows, value: rows, evidence: evidence)
        var then = check(ReadingResult(numbers: [counted] + own, rowsRead: rows, isOver: true))
        then.marks = found.tableMark.flatMap { RelationshipCheck.Marks($0) }
        return then
    }
}

extension RelationshipCheck {
    /// The one of `all` to show, since the numbers of two readings do not add
    /// up. One of every row counts more than a later one of some of them,
    /// unless that has already found more rows without a match, which are there
    /// at least. Of two that were read at one time the later in `all` counts.
    public static func shown(of all: [RelationshipCheck], now: Date = Date()) -> RelationshipCheck? {
        func time(_ check: RelationshipCheck) -> Date { check.evidence.readAt(by: now) ?? .distantPast }
        func last(_ checks: [RelationshipCheck]) -> RelationshipCheck? {
            checks.reduce(nil) { last, next in last.map { time($0) > time(next) } == true ? last : next }
        }
        let counted = all.filter { $0.withoutParent != nil }
        guard let whole = last(counted.filter { $0.evidence.count == .exact }) else { return last(counted) ?? last(all) }
        let more = counted.filter { $0.evidence.count != .exact && ($0.withoutParent ?? 0) > (whole.withoutParent ?? 0) }
        guard let part = last(more), time(part) > time(whole) else { return whole }
        return part
    }
}

extension Evidence {
    /// When it was read. A time that lies ahead comes from a clock that was
    /// wrong, and says nothing.
    public func readAt(by now: Date) -> Date? { readAt.flatMap { $0 > now ? nil : $0 } }

    /// Without the times that `readAt(by:)` does not take.
    public func timed(by now: Date) -> Evidence {
        var evidence = self
        evidence.readAt = readAt(by: now)
        if evidence.readAt == nil { evidence.readFrom = nil }
        return evidence
    }
}
