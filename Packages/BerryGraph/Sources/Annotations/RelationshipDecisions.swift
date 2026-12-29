import BerryDiagram
import BerryDriverKit
import BerryStore
import Foundation

/// The table and the columns that a column, or the columns of a key, refer to,
/// as one line of text such as `crm.customers (id)`. Reads back what it wrote,
/// also with dots, spaces and quotes in the names.
///
/// The text goes through `AnnotationText.checked` and into files whose
/// passwords are replaced. So a character that either could change, or that
/// stands between names here, is written as a code: `a.b` is `a\u{2e}b`. Names
/// in quotes would not do, since `password ("user id")` reads like a password.
///
/// `==` takes two normalization forms of a name for one. `RelationshipDecisions`
/// compares as the database does.
public struct RelationshipTarget: Sendable, Hashable, CustomStringConvertible {
    /// Without a `catalog`.
    public let table: TableRef
    /// In the order of the columns that refer to them.
    public let columns: [String]

    public init(table: TableRef, columns: [String]) {
        self.table = TableRef(database: table.database, name: table.name)
        self.columns = columns
    }

    /// Nil for a text in another form.
    public init?(_ text: String) {
        var names = [""], ends: [Unicode.Scalar] = []
        var rest = text.unicodeScalars[...]
        func take(_ expected: String) -> Bool {
            guard rest.starts(with: expected.unicodeScalars) else { return false }
            rest = rest.dropFirst(expected.unicodeScalars.count)
            return true
        }
        while let scalar = rest.popFirst() {
            switch scalar {
            case "\\":
                guard take("u{"), let end = rest.firstIndex(of: "}"), let code = UInt32(String(rest[..<end]), radix: 16),
                      let named = Unicode.Scalar(code)
                else { return nil }
                names[names.count - 1].unicodeScalars.append(named)
                rest = rest[rest.index(after: end)...]
            case ".", "(", ",", ")":
                // One blank stands before the columns, and one between them.
                if scalar == "(", names[names.count - 1].unicodeScalars.popLast() != " " { return nil }
                if scalar == ",", !take(" ") { return nil }
                ends.append(scalar)
                names.append("")
            default: names[names.count - 1].unicodeScalars.append(scalar)
            }
        }
        // Nothing stands behind the last bracket.
        guard names.removeLast().isEmpty, names.allSatisfy({ !$0.isEmpty }) else { return nil }
        let hasSchema = ends.first == ".", owners = hasSchema ? 2 : 1
        let between = Array(repeating: Unicode.Scalar(","), count: max(0, names.count - owners - 1))
        guard names.count > owners, ends == (hasSchema ? ["."] : []) + ["("] + between + [")"] else { return nil }
        self.init(table: TableRef(database: hasSchema ? names[0] : nil, name: names[owners - 1]), columns: Array(names[owners...]))
    }

    public var description: String {
        let owner = [table.database, table.name].compactMap { $0 }.map(Self.written).joined(separator: ".")
        return owner + " (" + columns.map(Self.written).joined(separator: ", ") + ")"
    }

    private static func written(_ name: String) -> String {
        let scalars = Array(name.unicodeScalars)
        var text = ""
        for (place, scalar) in scalars.enumerated() {
            // Not at an end, where a blank is cut off, and not two hyphens,
            // which begin a comment.
            let isBetween = place > 0 && place < scalars.count - 1 && scalars[place - 1] != scalar
            // `password (0x1F)` and `password 0x1F` have a value for a password.
            let beginsWord = place == 1 || (place > 1 && !scalars[place - 2].properties.isAlphabetic)
            let isNumber = (scalar == "x" || scalar == "X") && beginsWord && scalars[place - 1] == "0"
            // `password ($$` begins a text in dollar quotes.
            let isDollar = scalar == "$" && (place == 0 || !(scalars[place - 1] == "_" || isLetterOrDigit(scalars[place - 1])))
            if (isPlain(scalar) && !isNumber && !isDollar) || (isBetween && (scalar == " " || scalar == "-")) {
                text.unicodeScalars.append(scalar)
            } else {
                text += "\\u{" + String(scalar.value, radix: 16) + "}"
            }
        }
        return text
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
    }

    /// Letters, digits and signs. No quote, separator or character that nobody
    /// sees.
    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return isLetterOrDigit(scalar) || scalar == "_" || scalar == "$" }
        // The wide `=`, a symbol: what follows it in `password＝x` is masked.
        if scalar == "\u{FF1D}" { return false }
        return switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .nonspacingMark, .spacingMark,
             .enclosingMark, .decimalNumber, .letterNumber, .otherNumber, .mathSymbol, .currencySymbol, .otherSymbol:
            true
        default: false
        }
    }
}

extension RelationshipTarget {
    fileprivate var parts: [NamePart] { [.object(table.database), .object(table.name)] + columns.map { .column($0) } }

    /// One line of a value of `refersNotTo`: a target, or a text in another
    /// form, as from a later version. Nothing here matches such a text, and it
    /// is kept.
    struct Line {
        /// Ends a line that somebody wrote and that does not count until a
        /// person decides it again. It is no form of a target, so a version
        /// that does not know it keeps the line and counts nothing.
        private static let mark = "?"

        private(set) var text: String
        private(set) var target: RelationshipTarget?
        var isInDoubt = false

        init(_ target: RelationshipTarget) { (text, self.target) = (target.description, target) }

        private init(written: Substring) {
            isInDoubt = written.hasSuffix(Self.mark)
            text = String(isInDoubt ? written.dropLast() : written)
            target = RelationshipTarget(text)
        }

        static func all(in value: String) -> [Line] { value.split(separator: "\n").map(Line.init(written:)) }

        /// Those of a list. No line counts of one that is not `dismissed`.
        static func all(of list: SchemaAnnotation) -> [Line] {
            all(in: list.value).map { line in
                var line = line
                if list.state != .dismissed { line.isInDoubt = true }
                return line
            }
        }

        /// The same line about another target.
        mutating func refer(to target: RelationshipTarget) { (text, self.target) = (target.description, target) }

        var written: String { isInDoubt ? text + Self.mark : text }

        /// Without the doubt.
        func key(by rule: NameRule) -> String { target.map { rule.folded($0.parts) } ?? text }
    }

    /// `lines` as one value: sorted, and each once. A target can be decided and
    /// in doubt as well: when a table gets the name of another one, the line
    /// about that other one stays beside its own.
    static func list(_ lines: [Line], by rule: NameRule) -> String {
        var decided: Set<String> = [], doubted: Set<String> = []
        return lines.filter { line in
            let key = line.key(by: rule)
            return line.isInDoubt ? doubted.insert(key).inserted : decided.insert(key).inserted
        }.map(\.written).sorted().joined(separator: "\n")
    }

    /// `lines` without the doubt about what `others`, the list of somebody
    /// else, decides. A line in doubt beside a decided one of the same list is
    /// about another target that had the name before, so it stays.
    static func settled(_ lines: [Line], by others: [Line], _ rule: NameRule) -> [Line] {
        func decided(_ lines: [Line]) -> Set<String> { Set(lines.filter { !$0.isInDoubt }.map { $0.key(by: rule) }) }
        let settled = decided(others).subtracting(decided(lines))
        return lines.filter { !($0.isInDoubt && settled.contains($0.key(by: rule))) }
    }

    /// Whether two texts name the same target, in whatever spelling.
    static func isSame(_ one: String, _ other: String, by rule: NameRule) -> Bool {
        guard let one = RelationshipTarget(one), let other = RelationshipTarget(other) else { return false }
        return rule.folded(one.parts) == rule.folded(other.parts)
    }

    /// The targets of `values` as one value.
    static func list(_ values: [String], by rule: NameRule) -> String { list(values.flatMap { Line.all(in: $0) }, by: rule) }

    /// `value` after `change` for each line. As it is written when none of them
    /// changes.
    static func changing(_ value: String, by rule: NameRule, _ change: (inout Line) -> Void) -> String {
        let lines = Line.all(in: value)
        let changed = lines.map { line -> Line in
            var line = line
            change(&line)
            return line
        }
        return lines.map(\.written) == changed.map(\.written) ? value : list(changed, by: rule)
    }
}

/// Columns and what they may refer to: what a person decides about.
public struct RelationshipSubject: Sendable, Hashable {
    /// Of the columns.
    public let table: SchemaObjectKey
    public let columns: [String]
    public let target: RelationshipTarget

    public init(table: SchemaObjectKey, columns: [String], target: RelationshipTarget) {
        (self.table, self.columns, self.target) = (table, columns, target)
    }

    /// Nil where the key does not say which columns it refers to.
    public init?(_ key: ForeignKeyConstraint) {
        let referenced = key.pairs.compactMap(\.referencedColumn)
        guard key.isTargetKnown, !key.pairs.isEmpty, referenced.count == key.pairs.count else { return nil }
        self.init(
            table: SchemaObjectKey(database: key.source.database, name: key.source.name, kind: SchemaObjectKind.table.rawValue),
            columns: key.pairs.map(\.column), target: RelationshipTarget(table: key.target, columns: referenced)
        )
    }

    /// Of a guess that no person answered for.
    public init?(_ finding: Finding) {
        guard case .likelyRelationship(let target, let referenced) = finding.detail, let column = finding.place.column else { return nil }
        self.init(table: finding.table, columns: [column], target: RelationshipTarget(table: target, columns: [referenced]))
    }

    public var key: ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: TableRef(database: table.database, name: table.name), target: target.table, ordinal: 0,
            pairs: zip(columns, target.columns).map { .init(column: $0, referencedColumn: $1) }, isEnforced: nil, isValidated: nil
        )
    }
}

/// What people said about relationships that no foreign key declares: which
/// ones there are, and which ones are none. Nothing else decides one. A count
/// of the rows does not, and neither does a suggestion.
///
/// A target that is confirmed and ruled out at once, as after two files were
/// taken over, is not decided. Both entries stay, and `unsettled(in:)` has it.
/// It has whatever a person said that does not count, so nothing is passed over
/// in silence.
public struct RelationshipDecisions: Sendable {
    public enum Decision: Sendable, CaseIterable {
        case confirm, reject
        /// Neither of them any more.
        case takeBack
    }

    /// Why a target that somebody decided on does not count now.
    public enum Problem: Sendable, Equatable {
        /// The table that it refers to, or a column there, is not there.
        case noTarget
        /// One of its own columns is not there.
        case noColumn
        /// Another entry says the opposite.
        case contradicted
        /// A table or column that it names was removed and another one got the
        /// name, or its entry is a suggestion.
        case inDoubt
        /// A later version wrote it, in a form or a state that is not known
        /// here.
        case ofLaterVersion
    }

    /// A target that somebody decided on, and that counts.
    public struct Standing: Sendable, Equatable {
        /// Says who it was, and when. It can be about other targets too.
        public let entry: SchemaAnnotation
        /// In the spelling of the schema.
        public let subject: RelationshipSubject
        /// False for one that was ruled out.
        public let isConfirmed: Bool
        /// Whether a foreign key says by now that it is one. Known only of
        /// those of `standing(in:)`.
        public fileprivate(set) var isDeclared = false
    }

    /// One that does not count, so that it can be decided again.
    public struct Unsettled: Sendable, Equatable {
        public let entry: SchemaAnnotation
        /// As it is written, also in a form that is not known here.
        public let target: String
        public let problem: Problem

        public init(entry: SchemaAnnotation, target: String, problem: Problem) {
            (self.entry, self.target, self.problem) = (entry, target, problem)
        }

        /// Nil where nobody can decide it here, since a later version wrote it.
        public var subject: RelationshipSubject? {
            guard let columns = entry.place.referringColumns, let target = RelationshipTarget(target) else { return nil }
            return RelationshipSubject(table: entry.place.owner, columns: columns, target: target)
        }
    }

    private let entries: [SchemaAnnotation]
    private let index: PlaceIndex<Int>
    private let rule: NameRule

    /// - Parameter entries: also names, descriptions and answers to findings,
    ///   which are left out.
    /// - Parameter collation: of the database, as for `SchemaAnnotations`.
    public init(_ entries: [SchemaAnnotation], engine: SchemaSnapshot.Engine, collation: String?) {
        let rule = NameRule(engine: engine, takesCasesForOne: engine.takesCasesForOne(collation: collation))
        let decisions = entries.filter(\.field.isRelationship)
        var index = PlaceIndex<Int>(rule)
        for (spot, entry) in decisions.enumerated() { index.insert(spot, at: Self.parts(of: entry.place, entry.field)) }
        (self.entries, self.index, self.rule) = (decisions, index, rule)
    }

    /// Whether nobody decided anything.
    public var isEmpty: Bool { entries.isEmpty }

    /// Without the kind: a view and a table cannot have one name.
    private static func parts(of place: SchemaAnnotation.Place, _ field: SchemaAnnotation.Field) -> [NamePart] {
        [
            .object(place.object.database), .object(place.object.name), .word(place.isPart ? place.object.kind : ""),
            .column(place.column), .word(field.rawValue),
        ]
    }

    private func entry(_ field: SchemaAnnotation.Field, for columns: [String], in table: TableRef) -> SchemaAnnotation? {
        let key = SchemaObjectKey(database: table.database, name: table.name, kind: SchemaObjectKind.table.rawValue)
        return index[Self.parts(of: .referring(columns, of: key), field)].map { entries[$0] }
    }

    private func isSame(_ one: RelationshipTarget, _ other: RelationshipTarget) -> Bool { rule.folded(one.parts) == rule.folded(other.parts) }

    // MARK: What was decided

    /// What a person confirmed that `columns` refer to. Other guesses about
    /// them are then none. Whether the target is still there, `unsettled(in:)`
    /// says.
    public func target(of columns: [String], in table: TableRef) -> RelationshipTarget? {
        guard let target = confirmed(for: columns, in: table), !isListed(target, for: columns, in: table) else { return nil }
        return target
    }

    /// Whether a person ruled out this target. It says nothing about others.
    public func isRejected(_ target: RelationshipTarget, for columns: [String], in table: TableRef) -> Bool {
        guard isListed(target, for: columns, in: table) else { return false }
        return confirmed(for: columns, in: table).map { !isSame($0, target) } ?? true
    }

    private func confirmed(for columns: [String], in table: TableRef) -> RelationshipTarget? {
        guard let entry = entry(.refersTo, for: columns, in: table), entry.state == .confirmed else { return nil }
        return RelationshipTarget(entry.value)
    }

    private func isListed(_ target: RelationshipTarget, for columns: [String], in table: TableRef) -> Bool {
        guard let entry = entry(.refersNotTo, for: columns, in: table), entry.state == .dismissed else { return false }
        let key = rule.folded(target.parts)
        return RelationshipTarget.Line.all(in: entry.value).contains { !$0.isInDoubt && $0.key(by: rule) == key }
    }

    /// Who said it, for what `target(of:in:)` or `isRejected(_:for:in:)` tells.
    /// Nil where neither of them counts.
    public func standing(_ subject: RelationshipSubject) -> Standing? {
        let table = TableRef(database: subject.table.database, name: subject.table.name)
        let isConfirmed = target(of: subject.columns, in: table).map { isSame($0, subject.target) } == true
        guard isConfirmed || isRejected(subject.target, for: subject.columns, in: table),
              let entry = entry(isConfirmed ? .refersTo : .refersNotTo, for: subject.columns, in: table) else { return nil }
        return Standing(entry: entry, subject: subject, isConfirmed: isConfirmed)
    }

    /// The entry that goes when `subject` is confirmed: what a person said that
    /// the same columns refer to, whether it counts now or not. Show it before.
    public func replaced(by subject: RelationshipSubject) -> SchemaAnnotation? {
        let table = TableRef(database: subject.table.database, name: subject.table.name)
        guard let own = entry(.refersTo, for: subject.columns, in: table), own.source == .person else { return nil }
        return RelationshipTarget(own.value).map { isSame($0, subject.target) } == true ? nil : own
    }

    // MARK: Deciding

    /// What to pass to `SchemaAnnotations.confirm` in one call, with
    /// `AnnotationFacts(relationshipOf:in:on:)` as what was seen. A confirmed
    /// target is taken off the rejected ones, and the other way round.
    ///
    /// Each edit has the value that was read here, so what another window
    /// decided meanwhile comes back as a conflict. The other edit is saved all
    /// the same. Where the two then contradict each other, neither counts.
    ///
    /// Pass the conflicts through `conflicts(_:about:)`. To decide all the
    /// same, read the entries again and ask here again. With the value of the
    /// conflict as the former one, what the other window said about another
    /// target would go.
    public func edits(
        _ decision: Decision, _ target: RelationshipTarget, for columns: [String], in table: SchemaObjectKey
    ) -> [SchemaAnnotations.Edit] {
        let place = SchemaAnnotation.Place.referring(columns, of: table), ref = TableRef(database: table.database, name: table.name)
        let own = entry(.refersTo, for: columns, in: ref), list = entry(.refersNotTo, for: columns, in: ref)
        func edit(_ field: SchemaAnnotation.Field, _ value: String, over former: SchemaAnnotation?) -> SchemaAnnotations.Edit {
            .init(place: place, field: field, value: value, former: former?.value, state: field == .refersTo ? .confirmed : .dismissed)
        }
        var edits: [SchemaAnnotations.Edit] = []

        if decision == .confirm {
            edits.append(edit(.refersTo, target.description, over: own))
        } else if own.map({ RelationshipTarget($0.value).map { isSame($0, target) } ?? false }) ?? true {
            // Also without an entry: another window can have made one.
            edits.append(edit(.refersTo, "", over: own))
        }

        let key = rule.folded(target.parts), lines = list.map { RelationshipTarget.Line.all(of: $0) } ?? []
        // The entry counts once it is saved. A decision about one target
        // neither removes nor confirms what was said about another.
        let others = lines.filter { $0.key(by: rule) != key }
        if decision == .reject {
            edits.append(edit(.refersNotTo, RelationshipTarget.list(others + [RelationshipTarget.Line(target)], by: rule), over: list))
        } else if list == nil || others.count < lines.count {
            edits.append(edit(.refersNotTo, RelationshipTarget.list(others, by: rule), over: list))
        }
        return edits
    }

    /// `edits` for a subject, with what the database has for its columns now.
    ///
    /// - Parameter snapshot: also tells whether the columns are those of a
    ///   view. Without it nothing is known of them.
    public func change(
        _ decision: Decision, _ subject: RelationshipSubject, in snapshot: SchemaSnapshot?
    ) -> (edits: [SchemaAnnotations.Edit], seen: [SchemaAnnotation.Place: AnnotationFacts]) {
        let schema = snapshot.map { AnnotatedSchema($0) }
        let object = schema?.tableOrView(TableRef(database: subject.table.database, name: subject.table.name))
        let edits = self.edits(decision, subject.target, for: subject.columns, in: subject.table.of(kind: object?.key.kind ?? subject.table.kind))
        guard let object, let snapshot, object.definition != nil else { return (edits, [:]) }
        let facts = AnnotationFacts(relationshipOf: subject.columns, in: object, on: snapshot.engine)
        return (edits, Dictionary(edits.map { ($0.place, facts) }) { first, _ in first })
    }

    /// Those of `conflicts`, which `confirm` returned for the edits of a
    /// decision about `target`, that are about it. The edits also take back
    /// what another window can have said about `target`, and what is stored
    /// there about another one is no conflict with it.
    public func conflicts(_ conflicts: [AnnotationMerge.Conflict], about target: RelationshipTarget) -> [AnnotationMerge.Conflict] {
        let key = rule.folded(target.parts)
        return conflicts.filter { conflict in
            guard conflict.theirs.value.isEmpty, let mine = conflict.mine else { return true }
            return RelationshipTarget.Line.all(in: mine.value).contains { $0.key(by: rule) == key }
        }
    }

    // MARK: In a schema

    private enum Columns {
        /// In the spelling of the snapshot.
        case here(of: TableRef, [String])
        case fail(Problem)
        /// The snapshot does not have them, so `SchemaAnnotations.unattached`
        /// lists the entry, or it does not tell.
        case elsewhere
    }

    /// Everything that counts and has a place in `snapshot`, in its spelling.
    /// With `unsettled(in:)` and `SchemaAnnotations.unattached` these are all
    /// decisions of people.
    public func standing(in snapshot: SchemaSnapshot) -> [Standing] {
        var schema = AnnotatedSchema(snapshot)
        var found: [Standing] = [], keys: [TableRef: [ForeignKeyConstraint]] = [:]
        for entry in entries {
            guard case .here(let table, let columns) = Self.columns(of: entry, in: &schema) else { continue }
            for line in RelationshipTarget.Line.all(in: entry.value) {
                guard problem(of: line, in: entry, &schema) == nil, let written = line.target, let target = schema.spelled(written) else { continue }
                let subject = RelationshipSubject(
                    table: SchemaObjectKey(database: table.database, name: table.name, kind: entry.place.owner.kind), columns: columns, target: target
                )
                // Of a pair that contradicts itself the rejection has no
                // problem of its own.
                guard var known = standing(subject), known.entry.field == entry.field else { continue }
                if keys[table] == nil { keys[table] = schema.keys(of: table) }
                known.isDeclared = keys[table]?.contains { declares($0, subject.key) } == true
                found.append(known)
            }
        }
        return found
    }

    /// The confirmed ones that a key does not declare meanwhile, in the
    /// spelling of `snapshot`. Those that have no place in it are in
    /// `unsettled(in:)`. A line has the ID of the guess about the same columns.
    public func relationships(in snapshot: SchemaSnapshot) -> [DiagramRelationship] {
        standing(in: snapshot).filter { $0.isConfirmed && !$0.isDeclared }.map {
            DiagramRelationship(undeclared: $0.subject.key, evidence: DiagramEvidence(matchesName: false, isConfirmed: true))
        }
    }

    /// What people decided and what does not count now, with the reason, so
    /// that it can be decided again: each target by itself, as the text that
    /// `RelationshipTarget` reads. Those of an entry whose own table or column
    /// is gone are in `SchemaAnnotations.unattached` instead. A target that is
    /// confirmed and ruled out at once is listed at its confirmation alone.
    public func unsettled(in snapshot: SchemaSnapshot) -> [Unsettled] {
        var schema = AnnotatedSchema(snapshot)
        var found: [Unsettled] = []
        for entry in entries where entry.source == .person {
            let columns = Self.columns(of: entry, in: &schema)
            if case .elsewhere = columns { continue }
            for line in RelationshipTarget.Line.all(in: entry.value) {
                let reason: Problem? = if case .fail(let ofAll) = columns { ofAll } else { problem(of: line, in: entry, &schema) }
                if let reason { found.append(Unsettled(entry: entry, target: line.text, problem: reason)) }
            }
        }
        return found
    }

    private static func columns(of entry: SchemaAnnotation, in schema: inout AnnotatedSchema) -> Columns {
        let owner = entry.place.owner, table = TableRef(database: owner.database, name: owner.name)
        guard let columns = entry.place.referringColumns else { return .fail(.noColumn) }
        var source = table, own: [String] = []
        for column in columns {
            switch schema.find(column, of: table) {
            case .here(let place):
                source = TableRef(database: place.object.database, name: place.object.name)
                own.append(place.column ?? column)
            // The columns of the table were not read.
            case .unknown(_?): own.append(column)
            case .noColumn where columns.count > 1: return .fail(.noColumn)
            case .noObject, .noColumn, .noPart, .unknown(nil): return .elsewhere
            }
        }
        return .here(of: source, own)
    }

    /// Why `line` of `entry`, whose columns are there, does not count.
    private func problem(of line: RelationshipTarget.Line, in entry: SchemaAnnotation, _ schema: inout AnnotatedSchema) -> Problem? {
        guard entry.state != .suggested, !line.isInDoubt else { return .inDoubt }
        guard entry.field.takes(entry.state), let target = line.target else { return .ofLaterVersion }
        let columns = entry.place.referringColumns ?? []
        guard target.columns.count == columns.count, schema.spelled(target) != nil else { return .noTarget }
        let owner = entry.place.owner
        let isOpposed = entry.field == .refersTo
            && isListed(target, for: columns, in: TableRef(database: owner.database, name: owner.name))
        return isOpposed ? .contradicted : nil
    }

    /// Whether the foreign key `declared` has every pair of `key`, in whatever
    /// order and with whatever others. The names are compared as the server
    /// does it.
    public func declares(_ declared: ForeignKeyConstraint, _ key: ForeignKeyConstraint) -> Bool {
        func parts(_ table: TableRef) -> [NamePart] { [.object(table.database), .object(table.name)] }
        guard declared.isTargetKnown, rule.folded(parts(declared.source)) == rule.folded(parts(key.source)),
              rule.folded(parts(declared.target)) == rule.folded(parts(key.target)) else { return false }
        // On SQLite a key can name no column of its parent.
        let isWhole = declared.pairs.allSatisfy { $0.referencedColumn != nil }
        func pair(_ pair: ForeignKeyConstraint.Pair) -> String {
            rule.folded([.column(pair.column), .column(isWhole ? pair.referencedColumn : nil)])
        }
        return Set(key.pairs.map(pair)).isSubset(of: declared.pairs.map(pair))
    }
}

/// All that people decided about the relationships of a schema, for a screen
/// that shows it.
public struct DecidedRelationships: Sendable, Equatable {
    /// What counts.
    public let standing: [RelationshipDecisions.Standing]
    /// What does not count now. It must be on a screen: nothing else says that
    /// a decision has lost its effect.
    public let unsettled: [RelationshipDecisions.Unsettled]
    /// As they were read. Those of one schema are the same when the two lists
    /// are.
    public let decisions: RelationshipDecisions

    public init(_ decisions: RelationshipDecisions, in snapshot: SchemaSnapshot) {
        self.decisions = decisions
        standing = decisions.standing(in: snapshot)
        unsettled = decisions.unsettled(in: snapshot)
    }

    public static func == (one: Self, other: Self) -> Bool { one.standing == other.standing && one.unsettled == other.unsettled }
}

extension AnnotatedSchema {
    /// Of a table, or else of a view.
    fileprivate mutating func find(_ column: String, of table: TableRef) -> Found {
        let key = SchemaObjectKey(database: table.database, name: table.name, kind: SchemaObjectKind.table.rawValue)
        return find(SchemaAnnotation.Place(object: tableOrView(table)?.key ?? key, column: column))
    }

    /// `target` in the spelling of the schema, or as it is written where the
    /// schema does not tell. Nil when it is not there.
    mutating func spelled(_ target: RelationshipTarget) -> RelationshipTarget? {
        var table = target.table, columns: [String] = []
        for column in target.columns {
            switch find(column, of: target.table) {
            case .here(let place):
                table = TableRef(database: place.object.database, name: place.object.name)
                columns.append(place.column ?? column)
            case .unknown: columns.append(column)
            case .noObject, .noColumn, .noPart: return nil
            }
        }
        return RelationshipTarget(table: table, columns: columns)
    }

    fileprivate func keys(of table: TableRef) -> [ForeignKeyConstraint] {
        (tableOrView(table)?.rules?.foreignKeys ?? []).enumerated().map { place, key in
            key.constraint(of: table, name: key.name, ordinal: place, matchesPeriod: false)
        }
    }
}
