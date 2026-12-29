import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The words about relationships that no foreign key declares. Those about
/// their rows are in `RelationshipWords`.
enum RelationshipText {
    /// From the columns that refer to those they refer to.
    static func title(_ subject: RelationshipSubject) -> String {
        title(subject.table.qualifiedName, subject.columns, to: subject.target)
    }

    static func title(_ key: ForeignKeyConstraint) -> String {
        let referenced = RelationshipTarget(table: key.target, columns: key.pairs.compactMap(\.referencedColumn))
        return title(name(key.source), key.pairs.map(\.column), to: referenced)
    }

    private static func title(_ table: String, _ columns: [String], to target: RelationshipTarget) -> String {
        side(table, columns) + " → " + side(name(target.table), target.columns)
    }

    /// One that does not count can be in a form that is not known here.
    static func title(_ unsettled: RelationshipDecisions.Unsettled) -> String {
        unsettled.subject.map(title) ?? AnnotationScreenText.place(unsettled.entry.place) + " → " + AnnotationScreenText.shown(unsettled.target)
    }

    private static func name(_ table: TableRef) -> String {
        SchemaObjectKey(database: table.database, name: table.name, kind: SchemaObjectKind.table.rawValue).qualifiedName
    }

    private static func side(_ table: String, _ columns: [String]) -> String {
        let list = columns.map(AnnotationScreenText.shown).joined(separator: ", ")
        return AnnotationScreenText.shown(table) + (columns.count == 1 ? "." + list : " (" + list + ")")
    }

    /// Of the button.
    static func title(_ decision: RelationshipDecisions.Decision) -> String {
        switch decision {
        case .confirm: L("It Is a Relationship")
        case .reject: L("It Is Not")
        case .takeBack: L("Take Back Decision")
        }
    }

    static func done(_ decision: RelationshipDecisions.Decision) -> String {
        switch decision {
        case .confirm: L("Confirmed as a relationship.")
        case .reject: L("Ruled out as a relationship.")
        case .takeBack: L("The decision was taken back.")
        }
    }

    /// What was decided for the same columns, and goes with a new confirmation.
    static func replaced(_ entry: SchemaAnnotation) -> String {
        let target = RelationshipTarget(entry.value).map { side(name($0.table), $0.columns) } ?? AnnotationScreenText.shown(entry.value)
        return L("Confirming this one replaces: \(target). \(AnnotationScreenText.byline(entry))")
    }

    /// Beside a decision, whichever it was.
    static var declared: String { L("A foreign key declares it now.") }

    static func problem(_ problem: RelationshipDecisions.Problem) -> String {
        switch problem {
        case .noTarget: L("The table it refers to, or one of its columns, is not there.")
        case .noColumn: L("One of its own columns is not there.")
        case .contradicted: L("It is confirmed and ruled out at once, so neither counts.")
        case .inDoubt: L("A table or column of this name was removed or renamed since, so it is not certain what the decision is about.")
        case .ofLaterVersion: L("A newer version of BerryDB wrote it. This version keeps it and cannot use it.")
        }
    }

    /// When the rows were counted, and what has changed since.
    static func read(_ check: RelationshipCheck, _ change: RelationshipCheck.Change?, now: Date = Date()) -> String {
        let changed: String? = switch change {
        case .table?: L("The columns of the table have changed since")
        case .target?: L("The columns of the table it refers to have changed since")
        case nil: nil
        }
        let time = check.evidence.readAt(by: now).map { L("Read at \(ReadTime.text($0, now: now))") } ?? L("It is not known when")
        return [time, changed].compactMap(\.self).joined(separator: " · ")
    }

    static func noIndex(_ key: ForeignKeyConstraint) -> String {
        L("No index was found that begins with these columns: \(key.pairs.map(\.column).map(AnnotationScreenText.shown).joined(separator: ", ")).")
    }

    /// Beside a list of findings that lacks them.
    static func decided(_ count: Int) -> String { L("Likely relationships that are decided and not listed as findings: \(count)") }
}
