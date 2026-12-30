import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Observation

/// A relationship whose rows can be looked at.
enum RelationshipPlace: Hashable {
    /// One that no foreign key declares, or one of a key without a name.
    case columns(RelationshipSubject)
    /// A foreign key by its name.
    case key(SchemaAnnotation.Place)

    init(_ item: RowsToCheck.Item) { self = Self.of(item.subject, at: item.key) }

    /// - Parameter key: where a foreign key declares it. Without a name another
    ///   one can stand there, with rows of its own.
    private static func of(_ subject: RelationshipSubject, at key: SchemaAnnotation.Place?) -> Self {
        if let key, !key.isOfUnnamedConstraint { .key(key) } else { .columns(subject) }
    }

    /// Nil for a finding that is about no relationship.
    init?(_ finding: Finding) {
        switch finding.detail {
        case .likelyRelationship:
            guard let subject = RelationshipSubject(finding) else { return nil }
            self = .columns(subject)
        // Each of several has rows of its own, and the first is shown.
        case .rowsWithoutParent(let checks, let isDeclared):
            guard let subject = checks.first.flatMap({ RelationshipSubject($0.key) }) else { return nil }
            self = Self.of(subject, at: isDeclared ? finding.place : nil)
        // Nil is a foreign key. A server that can have one of these has a name
        // for each.
        case .constraintOff(nil), .constraintUnchecked(nil): self = .key(finding.place)
        case .constraintOff, .constraintUnchecked, .keyNearLimit, .oldTransactionIDs, .indexBroken, .noPrimaryKey, .columnAlwaysEmpty,
             .keyTypeDiffers, .referenceCycle, .indexRepeated, .indexIdle, .foreignKeyUnindexed, .upkeepBehind:
            return nil
        }
    }

    /// Whether `finding` tells of its rows. It can be about several
    /// relationships of the same columns.
    func isFound(in finding: Finding) -> Bool {
        guard case .rowsWithoutParent(let checks, _) = finding.detail else { return false }
        return switch self {
        case .columns(let subject): checks.contains { RelationshipSubject($0.key) == subject }
        case .key(let place): finding.place == place
        }
    }

    /// What the numbers are kept for. A foreign key can be made again with
    /// another target, so once its rows are known they count.
    ///
    /// - Parameter known: the relationship as far as it is known without them.
    func subject(of rows: RelationshipRows?, or known: RelationshipSubject? = nil) -> RelationshipSubject? {
        switch self {
        case .columns(let subject): subject
        case .key: rows?.subject ?? known
        }
    }

    func rows(in snapshot: SchemaSnapshot) -> RelationshipRows? {
        switch self {
        case .columns(let subject): RelationshipRows(subject, in: snapshot)
        case .key(let place): RelationshipRows(ofKeyAt: place, in: snapshot)
        }
    }
}

/// What was read of the rows of relationships, here and earlier, for every
/// screen of a window. It has counts and no value of a row, and it is gone
/// with the connection.
@MainActor @Observable
final class RelationshipChecks {
    /// Of each relationship the numbers of one reading.
    private(set) var all: [RelationshipSubject: RelationshipCheck] = [:]
    /// Those of this window, in the order in which they ended.
    @ObservationIgnored private var read: [RelationshipSubject: [RelationshipCheck]] = [:]
    /// Those of the store, which can be of this window too.
    private var kept: [RelationshipSubject: KeptRelationship] = [:]
    /// Counts the connections. The last result of a check that was closed can
    /// come after its connection has gone.
    @ObservationIgnored private(set) var connection = 0
    /// The last question to the store.
    @ObservationIgnored private var asked = 0
    /// The last one that was answered.
    @ObservationIgnored private var answered = 0

    func note(_ check: RelationshipCheck, of subject: RelationshipSubject) {
        // Before the first row there is nothing to say.
        guard check.rows != nil else { return }
        read[subject, default: []].append(check)
        all[subject] = shown(of: subject)
    }

    /// The number of a question to the store, for its answer.
    func ask() -> Int {
        asked += 1
        return asked
    }

    /// Takes what the store has now. One that is not in it stays: a diagram
    /// can know fewer tables than Insights. An answer that comes after that to
    /// a later question can be of an older schema, so it only adds to it.
    func take(_ found: [KeptRelationship], askedAs turn: Int) {
        let isLate = turn < answered
        answered = max(answered, turn)
        var next = kept
        for one in found where !isLate || next[one.subject] == nil { next[one.subject] = one }
        // Every list and every decision comes here, mostly with the same.
        guard next != kept else { return }
        kept = next
        for subject in next.keys { all[subject] = shown(of: subject) }
    }

    /// Of two that are of one reading, that of this window knows more.
    private func shown(of subject: RelationshipSubject) -> RelationshipCheck? {
        RelationshipCheck.shown(of: (kept[subject]?.checks ?? []) + (read[subject] ?? []))
    }

    /// What has changed since the numbers in `all` were read. Nil where nobody
    /// can tell.
    func change(of subject: RelationshipSubject) -> RelationshipCheck.Change? { kept[subject]?.marks?.change(since: all[subject]?.marks) }

    /// For another connection.
    fileprivate func reset() {
        connection += 1
        (all, read, kept) = ([:], [:], [:])
    }
}

/// The check of one screen, and what all screens of the window know.
///
/// A count decides nothing: nothing here writes a decision, and no decision is
/// made of what is here.
@MainActor @Observable
final class RelationshipRowsModel {
    /// The check whose panel is on the screen, with the rows as they were
    /// asked for: the schema can be read again meanwhile.
    struct Open {
        let place: RelationshipPlace
        let subject: RelationshipSubject
        let rows: RelationshipRows
        let reading: ReadingModel
        /// The row of Insights that has the panel: a relationship can be in
        /// several. Nil on a diagram.
        fileprivate(set) var row: FindingsModel.RowID?
    }

    /// Without it no button offers a check.
    let canRead: @MainActor () -> Bool
    let dialect: @MainActor () -> (any SQLDialect)?
    /// Makes what reads the rows once a person starts it in its panel. It keeps
    /// what the two tables are like with the numbers.
    @ObservationIgnored var newReading: @MainActor (TableReading, RelationshipCheck.Marks?) -> ReadingModel?
    /// Puts a statement in an editor and does not run it.
    @ObservationIgnored var openStatement: @MainActor (String) -> Void = { _ in }
    /// Hears that no check is open any more. One that makes room for another
    /// is not told.
    @ObservationIgnored var onClose: @MainActor () -> Void = {}
    /// One at a time. It is held here and not by its row, since the rows of a
    /// list come and go while it reads.
    private(set) var open: Open?
    var checks: [RelationshipSubject: RelationshipCheck] { known.all }
    let known: RelationshipChecks

    init(
        known: RelationshipChecks = RelationshipChecks(), canRead: @escaping @MainActor () -> Bool = { false },
        newReading: @escaping @MainActor (TableReading, RelationshipCheck.Marks?) -> ReadingModel? = { _, _ in nil },
        dialect: @escaping @MainActor () -> (any SQLDialect)? = { nil }
    ) {
        (self.known, self.canRead, self.newReading, self.dialect) = (known, canRead, newReading, dialect)
    }

    /// Shows what a check of `rows` takes. Nothing is read before a click
    /// there. The check of another relationship ends, and that of this one moves
    /// to `row`.
    func openCheck(_ place: RelationshipPlace, _ rows: RelationshipRows, in row: FindingsModel.RowID? = nil) {
        guard open?.place != place else {
            open?.row = row
            return
        }
        guard let subject = place.subject(of: rows), let asked = rows.reading,
              let reading = newReading(asked, rows.marks) else { return }
        open?.reading.close()
        // Also when the row is out of sight, or its screen was closed before
        // the last result.
        reading.onEnd = { [known, connection = known.connection] result, _, _ in
            if known.connection == connection { known.note(rows.check(result), of: subject) }
        }
        open = Open(place: place, subject: subject, rows: rows, reading: reading, row: row)
    }

    /// Ends the check, unless `isShown` says that its row is still there. What
    /// it counted until then stays.
    func close(unless isShown: (Open) -> Bool = { _ in false }) {
        guard let open, !isShown(open) else { return }
        open.reading.close()
        self.open = nil
        onClose()
    }

    /// The one to show, and while the rows are being read what they say so far.
    func check(of subject: RelationshipSubject) -> RelationshipCheck? {
        guard let open, open.subject == subject, let result = open.reading.result else { return checks[subject] }
        let check = open.rows.check(result)
        return check.rows == nil ? checks[subject] : check
    }

    /// The relationship that `RelationshipRowsView` shows below `finding`.
    static func subject(beside finding: Finding) -> RelationshipSubject? {
        guard case .rowsWithoutParent(let checks, _) = finding.detail else { return RelationshipSubject(finding) }
        return checks.first.flatMap { RelationshipSubject($0.key) }
    }

    /// What it says there, so that the text above leaves it out.
    func check(beside finding: Finding) -> RelationshipCheck? { Self.subject(beside: finding).flatMap { check(of: $0) } }

    /// For another connection.
    func reset() {
        known.reset()
        close()
    }
}
