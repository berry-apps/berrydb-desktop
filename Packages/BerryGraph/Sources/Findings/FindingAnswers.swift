import BerryDriverKit
import BerryStore

/// What a person wrote about a finding.
public struct FindingAnswer: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case answered
        /// Nothing needs to be done here, for the reason that the entry has.
        case setAside
        /// Nobody stands behind it here, as with one that was given while the
        /// connection led elsewhere, or a later version gave it a state that is
        /// not known here. The finding is still open.
        case suggested
    }

    /// Its place can be another one than that of the finding: a cycle has its
    /// answer at any of its tables. Save changes at the place of the entry.
    public let entry: SchemaAnnotation
    public let status: Status
    /// Whether what was found is not what the answer was given for. Nil when
    /// that is not known: the finding has no `mark`, or none was kept with the
    /// answer, as with one that was given in another schema.
    public let isChanged: Bool?
    /// Of a number that rises to a limit, when it has reached a later step
    /// than the text was written at, or can have. A finding that was set aside
    /// is open again then, and one that was answered stays answered. Nil where
    /// neither is so.
    public let rise: LimitRise?

    /// Whether a person gave it while the connection led to another server,
    /// database or file. It says nothing about this one until somebody saves
    /// it here.
    public var isFromElsewhere: Bool { entry.isFromElsewhere && entry.state.isOfAPerson }

    public init(entry: SchemaAnnotation, status: Status, isChanged: Bool? = nil, rise: LimitRise? = nil) {
        self.entry = entry
        self.status = status
        self.isChanged = isChanged
        self.rise = rise
    }
}

/// Finds the answers to findings among the entries of a database, as the server
/// compares names.
struct FindingAnswers {
    private let entries: [SchemaAnnotation]
    private let index: PlaceIndex<Int>
    private let rule: NameRule

    /// - Parameter entries: also names and descriptions, which are left out.
    /// - Parameter collation: of the database, as for `SchemaAnnotations`.
    init(_ entries: [SchemaAnnotation], engine: SchemaSnapshot.Engine, collation: String?) {
        let rule = NameRule(engine: engine, takesCasesForOne: engine.takesCasesForOne(collation: collation))
        let answers = entries.filter(\.field.isFinding)
        var index = PlaceIndex<Int>(rule)
        for (place, entry) in answers.enumerated() { index.insert(place, at: entry.parts) }
        (self.entries, self.index, self.rule) = (answers, index, rule)
    }

    func answer(to finding: Finding) -> FindingAnswer? {
        guard let entry = position(of: finding).map({ entries[$0] }) else { return nil }
        let status: FindingAnswer.Status = switch entry.state {
        case _ where entry.isFromElsewhere: .suggested
        case .confirmed: .answered
        case .dismissed: .setAside
        default: .suggested
        }
        let changes = entry.seen.flatMap { AnnotationFacts(finding).changed(since: $0, engine: rule.engine) }
        let isChanged = changes.map { !$0.isEmpty }
        return FindingAnswer(
            entry: entry, status: status, isChanged: isChanged,
            rise: status == .suggested ? nil : rise(of: finding, since: entry.seen, isOfAnotherLimit: isChanged)
        )
    }

    /// A share of another limit says nothing about this one, and neither does
    /// one of which nobody knows the limit. Without a share the text is taken
    /// for one of the first step, where such a finding begins.
    ///
    /// - Parameter isOfAnotherLimit: nil when that is not known.
    private func rise(of finding: Finding, since seen: AnnotationFacts?, isOfAnotherLimit: Bool?) -> LimitRise? {
        guard let now = finding.usedPercent else { return nil }
        if isOfAnotherLimit == true { return LimitRise(then: seen?.usedPercent, now: now, isOfAnotherLimit: true) }
        let isLimitKnown = isOfAnotherLimit == false || finding.mark == nil
        let then = isLimitKnown ? seen?.usedPercent : nil
        guard LimitStep(percent: then ?? 0).rawValue < LimitStep(percent: now).rawValue else { return nil }
        return LimitRise(then: then, now: now)
    }

    /// Where the answer is in `entries`.
    private func position(of finding: Finding) -> Int? {
        let field = SchemaAnnotation.Field.finding(finding.check)
        func answer(at place: SchemaAnnotation.Place) -> Int? { index[place.parts + [.word(field.rawValue)]] }
        if let own = answer(at: finding.place) { return own }
        // A cycle stands at the first of its tables by name, which is another
        // one after a table got a new name or joined it. A table is in one
        // cycle at most, so the answer at any of them is about this one.
        guard case .referenceCycle(let tables) = finding.detail else { return nil }
        return tables.sorted { ($0.database ?? "", $0.name) < ($1.database ?? "", $1.name) }.lazy.compactMap { table in
            answer(at: SchemaAnnotation.Place(
                object: SchemaObjectKey(database: table.database, name: table.name, kind: SchemaObjectKind.table.rawValue)
            ))
        }.first
    }

    /// Answers that no finding has any more, though its check ran: the index
    /// was dropped, or the key was added. The candidate is the finding of the
    /// same check that the answer may belong to now, at the same table, with
    /// what the answer was given for, and without an answer of its own. It is
    /// offered only when no other answer or finding is like it.
    ///
    /// The answers about a table that is gone are left out, since
    /// `SchemaAnnotations.unattached` lists them with its names. So are those
    /// about what `snapshot` does not cover or could not read.
    ///
    /// - Parameter ran: without a check that left out some tables, unless
    ///   `snapshot` says that it could not read those.
    func withoutFinding(
        among found: [Finding], ran: Set<Finding.Check>, in snapshot: SchemaSnapshot
    ) -> [(entry: SchemaAnnotation, candidate: Finding?)] {
        var answered: Set<Int> = []
        var free: [String: [Finding]] = [:]
        for finding in found {
            if let place = position(of: finding) {
                answered.insert(place)
            } else if let key = likeness(finding.check, finding.table, AnnotationFacts(finding).evidence) {
                free[key, default: []].append(finding)
            }
        }
        var schema = AnnotatedSchema(snapshot)
        let lost = entries.indices.filter { place in
            let entry = entries[place]
            guard !answered.contains(place), let check = entry.field.check, ran.contains(check) else { return false }
            return schema.tells(of: entry.place)
        }.map { entries[$0] }
        let keys = lost.map { entry in entry.field.check.flatMap { likeness($0, entry.place.owner, entry.seen?.evidence) } }
        let counts = Dictionary(keys.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        return zip(lost, keys).map { entry, key in
            guard let key, counts[key] == 1, let alike = free[key], alike.count == 1 else { return (entry: entry, candidate: nil) }
            return (entry: entry, candidate: alike[0])
        }
    }

    /// Equal for what may be about one thing. Nil without evidence: two
    /// findings of a table are then not known to be alike.
    private func likeness(_ check: Finding.Check, _ table: SchemaObjectKey, _ evidence: String?) -> String? {
        evidence.map { rule.folded(table.parts + [.word(check.rawValue), .word($0)]) }
    }
}
