import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// The checks of what was counted in the rows before. They ask no server and
/// read no store.
///
/// A number counts only while the table is what it was when its rows were
/// read. One from before a change is a gap, and so is one of which nobody can
/// tell.
struct RowChecks: Sendable {
    struct Result: Sendable {
        fileprivate(set) var found: [Finding] = []
        fileprivate(set) var gaps: [FindingGap] = []
        /// Tables of which nothing at all could be looked at are `left`.
        fileprivate(set) var extents: [Finding.Check.Known: StatisticsResult.Extent] = [:]
        fileprivate(set) var toCheck = RowsToCheck()
        /// See `FindingsReport.notAskedFor`.
        fileprivate(set) var notAskedFor: [Finding.Check.Known] = []
        /// Entries where a finding can be missing only because too little was
        /// counted, and tables where that is so for all of them.
        fileprivate var unsure: Set<String> = []
        fileprivate let names: NameRule

        /// Whether nobody can tell if what `entry` answers is still there.
        func isUnsure(of entry: SchemaAnnotation) -> Bool {
            [entry.place, .init(object: entry.place.owner)].contains { unsure.contains(key($0, entry.field)) }
        }

        fileprivate mutating func doubt(_ place: SchemaAnnotation.Place, _ check: Finding.Check.Known) {
            unsure.insert(key(place, .finding(.init(check))))
        }

        fileprivate mutating func take(_ looks: Looks, of check: Finding.Check.Known) {
            gaps += looks.gaps(of: check)
            extents[check] = looks.extent
        }

        private func key(_ place: SchemaAnnotation.Place, _ field: SchemaAnnotation.Field) -> String {
            names.folded(place.parts + [.word(field.rawValue)])
        }
    }

    /// What is known about one column or one relationship.
    private enum Answer<Found> {
        case found(Found)
        /// The whole table was read, or what was read is enough.
        case fine
        /// Some rows show nothing, which says nothing about the others.
        case partly
        case gap(Evidence.Reason)

        /// Why it is not known. Nil for what was looked at as a whole.
        var reason: Evidence.Reason? {
            switch self {
            case .found, .fine: nil
            case .partly: .rowsCheckedInPart
            case .gap(let reason): reason
            }
        }
        /// Whether something can be there that was not found.
        var isOpen: Bool {
            switch self {
            case .found, .fine: false
            case .partly, .gap: true
            }
        }
    }

    /// Counts the tables, each once however many of its columns or
    /// relationships a check looks at.
    fileprivate struct Looks {
        /// Nil for what was looked at as a whole.
        private var ofTables: [SchemaObjectKey: [Evidence.Reason?]] = [:]
        /// In the order in which they came.
        private var tables: [SchemaObjectKey] = []

        mutating func add(_ reason: Evidence.Reason?, of table: SchemaObjectKey) {
            if ofTables[table] == nil { tables.append(table) }
            ofTables[table, default: []].append(reason)
        }

        var extent: StatisticsResult.Extent {
            StatisticsResult.Extent(
                tables: ofTables.count, left: ofTables.values.filter { !$0.contains(nil) && !$0.contains(.rowsCheckedInPart) }.count
            )
        }

        func gaps(of check: Finding.Check.Known) -> [FindingGap] {
            FindingGap.all(of: check, tables.compactMap { table -> Evidence.Reason? in
                let all = ofTables[table] ?? []
                // That nobody looked is said only of a table where nobody did.
                if all.contains(nil), all.contains(.rowsNotChecked) { return .rowsCheckedInPart }
                return all.compactMap(\.self).min { FindingGap.order($0) < FindingGap.order($1) }
            })
        }
    }

    /// A relationship that one foreign key declares, or several over the same
    /// columns.
    private struct DeclaredKey: Sendable {
        /// Of the first of them by name.
        let place: SchemaAnnotation.Place
        private(set) var others: [SchemaAnnotation.Place] = []
        /// Nil where rows cannot tell, see `RelationshipCheck.reading`.
        let subject: RelationshipSubject?
        /// The server checks every row that is written, and has checked those
        /// that were there before.
        private(set) var isKept: Bool
        /// See `RowsToCheck.Ranked`.
        private(set) var isRare: Bool
        let declaration: RelationshipCheck.Declaration
        /// Nil where no rows of it were counted.
        let counted: KeptRelationship?

        init(_ rule: TableRules.ForeignKey, at place: SchemaAnnotation.Place, _ subject: RelationshipSubject?, counted: KeptRelationship?) {
            (self.place, self.subject, self.counted) = (place, subject, counted)
            (isKept, isRare, declaration) = (Self.isKept(rule), Self.isRare(rule), rule.declaration)
        }

        /// Whether a person has to look. Of a key that the server keeps only
        /// where rows without a match were there before one of the tables
        /// changed: the server does not look for them again.
        var isAsked: Bool {
            guard isKept else { return true }
            guard let counted, case .gap(.tableChanged) = RowChecks.answer(counted, isReadable: true) else { return false }
            return (counted.shown?.withoutParent ?? 0) > 0
        }

        /// What the server keeps for one key holds for the rows, whatever it
        /// says of the other.
        mutating func add(_ rule: TableRules.ForeignKey, at place: SchemaAnnotation.Place) {
            if place != self.place { others.append(place) }
            isKept = isKept || Self.isKept(rule)
            isRare = isRare || Self.isRare(rule)
        }

        static func isKept(_ rule: TableRules.ForeignKey) -> Bool { rule.isEnforced == true && rule.isValidated == true }
        private static func isRare(_ rule: TableRules.ForeignKey) -> Bool { rule.isEnforced == true && rule.isValidated == nil }
    }

    /// Nil when the numbers were not read.
    private let columns: Result?
    private let names: NameRule
    /// Of these it is not known which foreign keys they have, and why.
    private let withoutKeys: [(table: SchemaObjectKey, absence: Evidence.Reason)]
    private let keys: [DeclaredKey]
    private let counted: [RelationshipSubject: KeptRelationship]
    /// The keys that the server does not vouch for, in the order of the list.
    private let toCheck: [RowsToCheck.Ranked]
    /// The estimates of the server.
    private let tableRows: [ObjectKey: Int64]
    /// How far each was counted when the checks were first made. The order of the
    /// list goes by that, so that a row does not move while a person is at it.
    private let stagesAtFirst: [RelationshipSubject: RowsToCheck.Stage]?

    /// - Parameters:
    ///   - numbers: `Measurements.all()`, or nil when they could not be looked
    ///     up.
    ///   - tableRows: how many rows the tables have by the estimate of the
    ///     server, as far as it is known.
    ///   - former: these checks with fewer numbers.
    /// - Throws: `CancellationError` alone.
    init(
        _ snapshot: SchemaSnapshot, _ numbers: [TableRef: [Measurements.Kept]]?, tableRows: [ObjectKey: Int64] = [:], after former: RowChecks? = nil
    ) throws {
        names = NameRule(snapshot)
        let estimates = former?.tableRows ?? tableRows
        self.tableRows = estimates
        guard let numbers else {
            (self.columns, self.withoutKeys, self.keys, self.counted, self.toCheck) = (nil, [], [], [:], [])
            self.stagesAtFirst = former?.stagesAtFirst
            return
        }
        let tables = snapshot.objects.filter { $0.key.kind == SchemaObjectKind.table.rawValue }
            .sorted { ($0.key.name, $0.key.database ?? "") < ($1.key.name, $1.key.database ?? "") }.map(CatalogChecker.Table.init)
        var columns = try Self.emptyColumns(of: tables, on: snapshot.engine, numbers, names)

        let ofRelationships = numbers.filter { $0.value.contains { $0.number.measure.parentKey != nil } }
        // Made once, since it goes through all tables.
        let schema = AnnotatedSchema(snapshot)
        let known = Measurements.relationships(of: ofRelationships, in: schema)
        let counted = Dictionary(known.map { ($0.subject, $0) }, uniquingKeysWith: { first, _ in first })
        let stages: [RelationshipSubject: RowsToCheck.Stage] = counted.mapValues { $0.current.isEmpty ? .outdated : .counted }
        let stagesAtFirst = former?.stagesAtFirst ?? stages
        var keys: [DeclaredKey] = [], withoutKeys: [(table: SchemaObjectKey, absence: Evidence.Reason)] = []
        var toCheck: [RowsToCheck.Ranked] = []
        for table in tables {
            try Task.checkCancellation()
            guard table.knows(["foreign_keys"]) else {
                withoutKeys.append((table: table.object.key, absence: table.absence))
                continue
            }
            // Nobody has to look at what the server keeps. An answer that came
            // with a count of another Mac is still not told to be without its
            // finding.
            guard ofRelationships[table.ref] != nil || !table.rules.foreignKeys.allSatisfy(DeclaredKey.isKept) else {
                for rule in table.rules.foreignKeys { columns.doubt(Self.place(of: rule, in: table), .rowsWithoutParent) }
                continue
            }
            for key in Self.keys(of: table, in: schema, counted) {
                for place in key.others { columns.doubt(place, .rowsWithoutParent) }
                if key.isKept, key.counted == nil {
                    columns.doubt(key.place, .rowsWithoutParent)
                } else {
                    keys.append(key)
                }
                guard key.isAsked, let subject = key.subject else { continue }
                toCheck.append(RowsToCheck.Ranked(
                    .init(subject, key: key.place, declaration: key.declaration, tableRows: Self.rows(of: subject, estimates)), isRare: key.isRare,
                    isCounted: key.counted != nil, stage: stagesAtFirst[subject] ?? .never
                ))
            }
        }
        (self.columns, self.counted, self.keys, self.withoutKeys) = (columns, counted, keys, withoutKeys)
        self.stagesAtFirst = stagesAtFirst
        self.toCheck = toCheck.sorted(by: RowsToCheck.Ranked.isBefore)
    }

    private static func place(of rule: TableRules.ForeignKey, in table: CatalogChecker.Table) -> SchemaAnnotation.Place {
        .constraint(rule.name, columns: rule.columns, of: table.object.key)
    }

    /// The foreign keys of `table` by name, each relationship once: one reading
    /// answers for all keys over the same columns.
    private static func keys(
        of table: CatalogChecker.Table, in schema: AnnotatedSchema, _ counted: [RelationshipSubject: KeptRelationship]
    ) -> [DeclaredKey] {
        var keys: [DeclaredKey] = [], known: [RelationshipSubject: Int] = [:]
        let byName = table.rules.foreignKeys.enumerated().sorted { ($0.element.name ?? "", $0.offset) < ($1.element.name ?? "", $1.offset) }
        for (ordinal, rule) in byName {
            let constraint = rule.constraint(of: table.ref, name: rule.name, ordinal: ordinal, matchesPeriod: false)
            let subject = RelationshipCheck.reading(of: constraint, in: schema)?.subject, place = Self.place(of: rule, in: table)
            if let first = subject.flatMap({ known[$0] }) {
                keys[first].add(rule, at: place)
                continue
            }
            if let subject { known[subject] = keys.count }
            keys.append(DeclaredKey(rule, at: place, subject, counted: subject.flatMap { counted[$0] }))
        }
        return keys
    }

    /// What a decision changes is worked out here, so that it shows without
    /// another run of the checks.
    ///
    /// - Parameter snapshot: that of `init`.
    func run(_ decided: DecidedRelationships, in snapshot: SchemaSnapshot) -> Result {
        guard var result = columns else {
            var result = Result(names: names)
            result.gaps = Finding.Check.Known.allCases.filter(\.needsRows).map { FindingGap(check: .init($0), reason: .notGiven) }
            return result
        }
        let check = Finding.Check.Known.rowsWithoutParent
        var looks = Looks(), found: [SchemaAnnotation.Place: Broken] = [:], broken: Set<RelationshipSubject> = []
        /// A key that the server keeps is no gap whatever was counted, and a
        /// row without a match is there all the same: a session of PostgreSQL
        /// whose `session_replication_role` is `replica` writes without the
        /// check of foreign keys, and the key still counts as validated.
        /// https://www.postgresql.org/docs/current/runtime-config-client.html#GUC-SESSION-REPLICATION-ROLE
        func look(_ known: KeptRelationship?, at place: SchemaAnnotation.Place, isReadable: Bool, isDeclared: Bool, isAsked: Bool = true) {
            let answer = Self.answer(known, isReadable: isReadable)
            if isAsked { looks.add(answer.reason, of: place.owner) }
            if answer.isOpen { result.doubt(place, check) }
            if case .found(let count) = answer, let subject = known?.subject {
                found[place, default: Broken()].add(count, subject.target, isDeclared: isDeclared)
                broken.insert(subject)
            }
        }
        for (table, absence) in withoutKeys {
            looks.add(absence, of: table)
            result.doubt(.init(object: table), check)
        }
        for key in keys { look(key.counted, at: key.place, isReadable: key.subject != nil, isDeclared: true, isAsked: key.isAsked) }
        let confirmed = decided.standing.filter { $0.isConfirmed && !$0.isDeclared }.map(\.subject)
        let readable = Self.readable(confirmed, in: snapshot)
        for subject in confirmed {
            look(kept(subject), at: .referring(subject.columns, of: subject.table), isReadable: readable.contains(subject), isDeclared: false)
        }
        // The finding has the way to its rows too.
        let listed = list(with: confirmed.filter(readable.contains)).filter { !broken.contains(Self.ofTable($0.item.subject)) }
        result.toCheck = RowsToCheck(listed)
        for one in decided.unsettled { result.doubt(one.entry.place, check) }
        result.found += found.sorted { Self.order($0.key) < Self.order($1.key) }.compactMap { $0.value.finding(at: $0.key) }
        result.take(looks, of: check)
        return result
    }

    /// Those whose rows can tell: a view has no key that finds one row at most.
    private static func readable(_ confirmed: [RelationshipSubject], in snapshot: SchemaSnapshot) -> Set<RelationshipSubject> {
        guard !confirmed.isEmpty else { return [] }
        let schema = AnnotatedSchema(snapshot)
        return Set(confirmed.filter { RelationshipCheck.reading(of: $0.key, in: schema) != nil })
    }

    /// The keys, with those of `confirmed`, which no key declares.
    private func list(with confirmed: [RelationshipSubject]) -> [RowsToCheck.Ranked] {
        let more = confirmed.map { subject in
            RowsToCheck.Ranked(
                .init(subject, tableRows: Self.rows(of: subject, tableRows)), isCounted: kept(subject) != nil,
                stage: stagesAtFirst?[Self.ofTable(subject)] ?? .never
            )
        }
        return more.isEmpty ? toCheck : (toCheck + more).sorted(by: RowsToCheck.Ranked.isBefore)
    }

    private static func order(_ place: SchemaAnnotation.Place) -> (String, String, String, String) {
        (place.object.name, place.object.database ?? "", place.column ?? "", place.object.kind)
    }

    /// `finding` with what was counted of the relationship that it guesses.
    /// Whether the guess is right is still for a person to say.
    func withCount(_ finding: Finding) -> Finding {
        guard !counted.isEmpty, let subject = RelationshipSubject(finding), let known = kept(subject), let check = known.shown else {
            return finding
        }
        var finding = finding
        finding.counted = Finding.Counted(check: check, change: known.marks?.change(since: check.marks))
        return finding
    }

    /// Of its table.
    private static func rows(of subject: RelationshipSubject, _ estimates: [ObjectKey: Int64]) -> Int64? {
        estimates[ObjectKey(database: subject.table.database, name: subject.table.name)]
    }

    private func kept(_ subject: RelationshipSubject) -> KeptRelationship? { counted[Self.ofTable(subject)] }

    /// The numbers name a view as a table.
    private static func ofTable(_ subject: RelationshipSubject) -> RelationshipSubject {
        let table = subject.table.of(kind: SchemaObjectKind.table.rawValue)
        return RelationshipSubject(table: table, columns: subject.columns, target: subject.target)
    }

    // MARK: Rows without a match

    /// One row is enough, so a part of the table can show it too.
    ///
    /// - Parameter isReadable: whether its rows can tell.
    private static func answer(_ known: KeptRelationship?, isReadable: Bool) -> Answer<RelationshipCheck> {
        guard let known else { return .gap(isReadable ? .rowsNotChecked : .notGiven) }
        guard let shown = RelationshipCheck.shown(of: known.current), let missing = shown.withoutParent else {
            return .gap(known.checks.contains { known.isCurrent($0) == false } ? .tableChanged : .notGiven)
        }
        if missing > 0 { return .found(shown) }
        return shown.evidence.count == .exact ? .fine : .partly
    }

    /// The relationships of one place, which are one finding: an answer
    /// belongs to a place.
    private struct Broken {
        private var checks: [(target: String, check: RelationshipCheck)] = []
        private var isDeclared = false

        mutating func add(_ check: RelationshipCheck, _ target: RelationshipTarget, isDeclared: Bool) {
            if isDeclared { self.isDeclared = true }
            let target = target.description
            if !checks.contains(where: { $0.target == target }) { checks.append((target, check)) }
        }

        /// The mark is the targets. How many rows there are is no reason to
        /// ask a person again.
        func finding(at place: SchemaAnnotation.Place) -> Finding? {
            let sorted = checks.sorted { $0.target < $1.target }
            func time(_ evidence: Evidence) -> Date { evidence.readAt ?? .distantPast }
            guard let oldest = sorted.map(\.check.evidence).min(by: { time($0) < time($1) }) else { return nil }
            return Finding(
                place: place, detail: .rowsWithoutParent(sorted.map(\.check), isDeclared: isDeclared), evidence: oldest,
                mark: CatalogChecker.mark(sorted.map(\.target))
            )
        }
    }

    // MARK: Columns that are always empty

    private static func emptyColumns(
        of tables: [CatalogChecker.Table], on engine: SchemaSnapshot.Engine, _ numbers: [TableRef: [Measurements.Kept]], _ names: NameRule
    ) throws -> Result {
        let check = Finding.Check.Known.columnAlwaysEmpty
        var result = Result(names: names), looks = Looks(), isLeft = false
        for table in tables {
            try Task.checkCancellation()
            let key = table.object.key, isKnown = table.knows([]), kept = numbers[table.ref] ?? []
            let columns = table.object.definition?.columnsWithNull(on: engine) ?? []
            let counted = kept.compactMap { kept -> String? in
                guard case .filled(let name) = kept.number.measure, kept.number.value != nil else { return nil }
                return name
            }
            // A table counts for this check once a person had one of these
            // columns counted. A check of a relationship counts its own columns
            // on the way, and nobody asked about the others with it.
            let ofRelationships = Set(kept.compactMap(\.number.measure.parentKey).flatMap(\.columns))
            let isAsked = counted.contains { name in
                !ofRelationships.contains(name) && (!isKnown || columns.contains { $0.name == name })
            }
            if !isAsked, !isKnown || !columns.isEmpty { isLeft = true }
            guard isKnown else {
                if isAsked { looks.add(table.absence, of: key) }
                result.doubt(table.place(), check)
                continue
            }
            let mark = counted.isEmpty ? nil : Measurements.mark(of: table.object)
            for column in columns {
                let answer = Self.answer(column.name, kept, mark)
                // A person can have answered what was found before the table
                // changed, so it is told that nobody knows it now.
                if isAsked || answer.isOpen && Self.wasEmpty(column.name, kept) { looks.add(answer.reason, of: key) }
                if answer.isOpen { result.doubt(table.place(column.name), check) }
                if case .found(let count) = answer {
                    result.found.append(Finding(
                        place: table.place(column.name), detail: .columnAlwaysEmpty(rows: count.rows), evidence: count.evidence
                    ))
                }
            }
        }
        result.take(looks, of: check)
        // What a check of a relationship found of its own column counts as looked
        // at.
        if isLeft, looks.extent.tables == 0, result.found.isEmpty { result.notAskedFor = [check] }
        return result
    }

    /// Whether a count of every row found no value, whatever the table was like
    /// then.
    private static func wasEmpty(_ column: String, _ kept: [Measurements.Kept]) -> Bool {
        kept.contains { kept in
            let evidence = kept.number.evidence
            return kept.number.measure == .filled(column) && kept.number.value == 0 && evidence.count == .exact && (evidence.rowsRead ?? 0) > 0
        }
    }

    /// Only a reading of every row can say that a column is always empty, and
    /// one row with a value is enough to say that it is not. How many rows
    /// there were comes from the same reading.
    ///
    /// - Parameter mark: of the table as it is now, nil when it is not known.
    private static func answer(
        _ column: String, _ kept: [Measurements.Kept], _ mark: String?
    ) -> Answer<(rows: Int64, evidence: Evidence)> {
        let counted = kept.filter { $0.number.measure == .filled(column) && $0.number.value != nil }
        guard !counted.isEmpty else { return .gap(.rowsNotChecked) }
        let current = counted.filter { mark != nil && $0.tableMark == mark }
        guard !current.isEmpty else {
            return .gap(counted.contains { mark != nil && $0.tableMark != nil } ? .tableChanged : .notGiven)
        }
        if current.contains(where: { $0.number.value != 0 }) { return .fine }
        guard let evidence = current.map(\.number.evidence).first(where: { $0.count == .exact }), let rows = evidence.rowsRead else {
            return .partly
        }
        return rows == 0 ? .fine : .found((rows: rows, evidence: evidence))
    }
}
