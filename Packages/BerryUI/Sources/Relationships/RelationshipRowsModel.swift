import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Observation

/// A relationship whose rows can be looked at.
enum RelationshipPlace: Hashable {
    /// One that no foreign key declares.
    case columns(RelationshipSubject)
    /// The foreign key of a finding, which is off or was not checked.
    case key(SchemaAnnotation.Place)

    /// Nil for a finding that is about no relationship.
    init?(_ finding: Finding) {
        switch finding.detail {
        case .likelyRelationship:
            guard let subject = RelationshipSubject(finding) else { return nil }
            self = .columns(subject)
        // Nil is a foreign key.
        case .constraintOff(nil), .constraintUnchecked(nil): self = .key(finding.place)
        case .constraintOff, .constraintUnchecked, .keyNearLimit, .oldTransactionIDs, .indexBroken, .noPrimaryKey, .keyTypeDiffers,
             .referenceCycle, .indexRepeated, .indexIdle, .foreignKeyUnindexed, .upkeepBehind:
            return nil
        }
    }

    /// What the numbers are kept for. A foreign key can be made again with
    /// another target, so before its rows are known nobody can tell.
    func subject(of rows: RelationshipRows?) -> RelationshipSubject? {
        switch self {
        case .columns(let subject): subject
        case .key: rows?.subject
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
    }

    /// Without it no button offers a check.
    let canRead: @MainActor () -> Bool
    let dialect: @MainActor () -> (any SQLDialect)?
    /// Makes what reads the rows once a person starts it in its panel. It keeps
    /// what the two tables are like with the numbers.
    @ObservationIgnored var newReading: @MainActor (TableReading, RelationshipCheck.Marks?) -> ReadingModel?
    /// Puts a statement in an editor and does not run it.
    @ObservationIgnored var openStatement: @MainActor (String) -> Void = { _ in }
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
    /// there. The check of another relationship ends.
    func openCheck(_ place: RelationshipPlace, _ rows: RelationshipRows) {
        guard open?.place != place, let subject = place.subject(of: rows), let asked = rows.reading,
              let reading = newReading(asked, rows.marks) else { return }
        close()
        // Also when the row is out of sight, or its screen was closed before
        // the last result.
        reading.onEnd = { [known, connection = known.connection] result, _, _ in
            if known.connection == connection { known.note(rows.check(result), of: subject) }
        }
        open = Open(place: place, subject: subject, rows: rows, reading: reading)
    }

    /// Ends the check, unless `isShown` says that its row is still there. What
    /// it counted until then stays.
    func close(unless isShown: (RelationshipPlace) -> Bool = { _ in false }) {
        guard let open, !isShown(open.place) else { return }
        open.reading.close()
        self.open = nil
    }

    /// The one to show, and while the rows are being read what they say so far.
    func check(of subject: RelationshipSubject) -> RelationshipCheck? {
        guard let open, open.subject == subject, let result = open.reading.result else { return checks[subject] }
        let check = open.rows.check(result)
        return check.rows == nil ? checks[subject] : check
    }

    /// For another connection.
    func reset() {
        known.reset()
        close()
    }
}
