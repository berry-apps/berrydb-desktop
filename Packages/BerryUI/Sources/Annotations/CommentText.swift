import BerryCore
import BerryDriverKit
import Foundation

/// The words about the comments that the database keeps.
enum CommentText {
    /// Of a table, a view or a column. `description` is what BerryDB keeps
    /// about it, which stands beside it.
    static func onPage(_ comment: String?, description: String?) -> String {
        guard let comment else { return L("No comment in the database") }
        return comment == description ? L("The comment in the database says the same.") : AnnotationScreenText.comment(comment)
    }

    /// The way to the field. One that was not read may be there.
    static func edit(isAbsent: Bool) -> String { isAbsent ? L("Add Comment…") : L("Edit Comment…") }

    static func notRead(_ reason: String) -> String { L("Comment in the database not read: \(reason)") }

    static func saved(isFinal: Bool) -> String {
        isFinal ? L("Comment saved.") : L("The comment becomes permanent when the open transaction is committed.")
    }

    static func place(_ edit: CommentEdit) -> String { AnnotationScreenText.place(edit.place) }

    static let otherSheetIsOpen = L("Names or comments are already being edited in another window of this connection. Finish that first.")

    /// Above the comment that is there now, unless there is none.
    static func changed(to now: String) -> String {
        now.isEmpty
            ? L("This comment was removed from the database after the field was opened.")
            : L("This comment was changed in the database after the field was opened. It is now:")
    }

    // MARK: Why one cannot be written

    /// - Parameter column: the name of the column, when it is the comment of
    ///   one.
    static func reason(_ obstacle: CommentObstacle, column: String? = nil) -> String {
        switch obstacle {
        case .notOnThisServer: L("BerryDB cannot write comments on this kind of server.")
        case .notForViews: L("MySQL and MariaDB have no comments for views.")
        case .tooLong(let limit, let isBytes):
            isBytes
                ? L("The comment is too long. It can take \(limit) bytes, at least two for each character.")
                : L("The comment is too long. It can have \(limit) characters.")
        case .characterNotSupported: L("MySQL and MariaDB cannot keep emoji and some rare characters in a comment.")
        case .cutOff: L("Only the start of the comment that is there could be read, so it is not replaced here.")
        case .memoryOptimized: L("SQL Server has no comments for memory-optimized tables.")
        case .notFound: L("It was not found in the database.")
        case .notRead: L("What the database has as the comment could not be read, so it is not replaced here.")
        case .column(let reason): blockedEditMessage(BlockedEdit(subject: .column(UUID()), name: column ?? "", reason: reason))
        case .notOwner: L("Your login lacks the rights of the owner, which PostgreSQL asks for.")
        case .missingPrivilege(let privilege): L("Your login lacks \(privilege).")
        }
    }

    // MARK: In the review

    static func leftOut(_ edit: CommentEdit, _ obstacle: CommentObstacle) -> String {
        L("Not included: \(place(edit)). \(reason(obstacle, column: edit.column))")
    }

    /// When no edit has a statement.
    static func nothingToReview(_ plan: CommentPlan) -> String {
        guard let first = plan.refused.first else { return L("There is nothing to change: the database has this comment already.") }
        guard plan.refused.count > 1 else { return reason(first.obstacle, column: first.edit.column) }
        return plan.refused.map { leftOut($0.edit, $0.obstacle) }.joined(separator: "\n")
    }

    /// The comment that goes, below the statement that replaces it.
    static func notes(of plan: CommentPlan) -> [Int: String] {
        var notes: [Int: String] = [:]
        for index in plan.statements.indices {
            let edits = plan.edits(ofStatement: index)
            let lines = edits.compactMap { edit in
                former(edit).map { edits.count > 1 ? "\(edit.column ?? ""): \($0)" : $0 }
            }
            if !lines.isEmpty { notes[index] = lines.joined(separator: "\n") }
        }
        return notes
    }

    private static func former(_ edit: CommentEdit) -> String? {
        guard let old = edit.old, !old.isEmpty else { return nil }
        let line = linesJoined(old)
        let start = AnnotationScreenText.shown(line)
        guard line.unicodeScalars.count > 200 else { return edit.new == nil ? L("Removes “\(start)”") : L("Replaces “\(start)”") }
        return edit.new == nil
            ? L("Removes a comment of \(old.count) characters. It begins with “\(start)”")
            : L("Replaces a comment of \(old.count) characters. It begins with “\(start)”")
    }

    // MARK: After the run

    /// What became of the edits when a run failed. Nil when nothing was saved.
    static func partial(_ outcome: CommentPlan.Outcome) -> String? {
        func places(_ edits: [CommentEdit]) -> String { firstNames(edits.map(place)) }
        let parts = [
            outcome.saved.isEmpty ? nil : L("Comments saved: \(outcome.saved.count) (\(places(outcome.saved)))"),
            outcome.unknown.isEmpty ? nil : L("Not known whether they were saved: \(outcome.unknown.count) (\(places(outcome.unknown)))"),
        ].compactMap { $0 }
        guard !parts.isEmpty else { return nil }
        return (parts + [L("These statements cannot run again. Close the review and open it again for the rest.")]).joined(separator: "\n")
    }

    /// Why a run failed, with the missing right in front of the words of the
    /// server.
    static func failure(_ error: any Error, _ outcome: CommentPlan.Outcome) -> String {
        let ownReason = outcome.needsCopy ? needsCopy : outcome.isLocked ? tableLockedMessage : nil
        return [outcome.missingRight.map { reason($0) }, failure(error, ownReason: ownReason)].compactMap { $0 }.joined(separator: "\n")
    }

    static func failure(_ error: any Error, ownReason: String? = nil) -> String {
        switch error {
        case ObjectReader.Refusal.waitWasStopped: DriverError.cancelled.localizedDescription
        default: reviewFailureMessage(error, ownReason: ownReason)
        }
    }

    /// In place of the server's "Try ALGORITHM=COPY", which the review does
    /// not offer. MySQL 8.4.13 refuses the comment of every column of a table
    /// with such a CHECK. The statement holds the definition of the column as
    /// the review read it, so an old one must not run as a copy: it would take
    /// a later change of the type back.
    static let needsCopy = L("The server could make this change only by copying the whole table, so this statement changed nothing. The reason can be a CHECK in the table, a generated column, or a column that was changed after the review was opened. To let the server copy the table, open the review again, copy the statement, put ALGORITHM=COPY in place of ALGORITHM=INPLACE and run it in the editor at a quiet time. The table may take no writes until the copy is done.")
}
