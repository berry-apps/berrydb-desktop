import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// Why no review was opened, in words for a person.
struct CommentsNotReviewed: LocalizedError {
    let errorDescription: String?
}

/// The server has other comments than those that the edits were to replace,
/// so no review was opened.
public struct CommentsChangedMeanwhile: Error {
    /// Those edits, with the comment that is there now as `old`.
    public let edits: [CommentEdit]

    public init(edits: [CommentEdit]) { self.edits = edits }
}

extension CommentEdit {
    init(_ object: SchemaObject, column: String?, old: String? = nil, new: String? = nil) {
        self.init(object: object.ref, kind: object.kind == .view ? .view : .table, column: column, old: old, new: new)
    }

    /// As the names and descriptions know it. A materialized view is a view
    /// there.
    var place: SchemaAnnotation.Place {
        let kind: SchemaObjectKind = kind == .table ? .table : .view
        return .init(object: SchemaObjectKey(database: object.database, name: object.name, kind: kind.rawValue), column: column)
    }
}

/// The comments that the database keeps.
extension WorkspaceViewModel {
    /// Shows the statements. `onApplied` gets the edits that were saved, also
    /// when a later one failed. It is not called for a transaction that the
    /// person holds open: a ROLLBACK would take them back. The schema is read
    /// again when that one ends.
    ///
    /// Throws, with a text for the person, when there is no statement to show:
    /// on a read-only connection, when every edit is refused, and when every
    /// comment is there already. The same while a sheet about names or
    /// comments is open, in which something can have been typed.
    ///
    /// Throws `CommentsChangedMeanwhile` when the server has another comment
    /// than the `old` of an edit, which is nil also for one that was not read.
    /// To replace it all the same, pass the edits of the error.
    ///
    /// All objects have to be in one database, which their `catalog` names on
    /// SQL Server. The run is refused while another one is current.
    public func reviewComments(_ edits: [CommentEdit], onApplied: @escaping @MainActor ([CommentEdit]) -> Void) async throws {
        try refuseOverOpenSheet()
        let (plan, bound) = try await commentPlan(for: edits)
        // Another window can have opened one meanwhile.
        try refuseOverOpenSheet()
        annotationSheet = .reviewing(commentReview(of: plan, on: bound, onApplied: { saved, canBeRolledBack in
            if !canBeRolledBack { onApplied(saved) }
        }) { [weak self] in
            if case .reviewing? = self?.annotationSheet { self?.annotationSheet = nil }
        })
    }

    /// The same for the text of a field, over that field. `onSaved` is told
    /// whether the comment is permanent.
    func reviewComment(_ edit: CommentEdit, from draft: CommentDraft, onSaved: @escaping @MainActor (Bool) -> Void) async throws {
        let (plan, bound) = try await commentPlan(for: [edit])
        guard case .comment(let open)? = annotationSheet, open === draft else { throw CancellationError() }
        draft.review = commentReview(of: plan, on: bound, onApplied: { _, canBeRolledBack in onSaved(!canBeRolledBack) }) { [weak self, weak draft] in
            if case .comment(let open)? = self?.annotationSheet, open === draft { self?.annotationSheet = nil }
        }
    }

    private func refuseOverOpenSheet() throws {
        guard !bringsAnnotationSheetToFront() else { throw CommentsNotReviewed(errorDescription: CommentText.otherSheetIsOpen) }
    }

    private func commentPlan(for edits: [CommentEdit]) async throws -> (plan: CommentPlan, bound: Session) {
        guard let session else { throw DriverError.notConnected }
        guard !isReadOnlySession else { throw CommentsNotReviewed(errorDescription: ReadOnlyText.reason) }
        let plan = try await CommentPlan.read(edits, on: session)
        // The field can be closed while the server is asked.
        try Task.checkCancellation()
        guard self.session?.id == session.id else { throw DriverError.notConnected }
        guard !plan.statements.isEmpty else { throw CommentsNotReviewed(errorDescription: CommentText.nothingToReview(plan)) }
        guard plan.changed.isEmpty else { throw CommentsChangedMeanwhile(edits: plan.changed) }
        return (plan, session.requiring(database: plan.database))
    }

    /// `onApplied` is also told whether the edits can still be rolled back.
    /// `close` closes the sheet that was opened for it, and no other.
    private func commentReview(
        of plan: CommentPlan, on bound: Session, onApplied: @escaping @MainActor ([CommentEdit], Bool) -> Void,
        close: @escaping @MainActor () -> Void
    ) -> ReviewChangesSheetModel {
        let progress = SchemaRunOutcome()
        return ReviewChangesSheetModel(
            statements: plan.statements, notes: CommentText.notes(of: plan),
            notices: plan.refused.map { CommentText.leftOut($0.edit, $0.obstacle) }, changesSchema: true,
            details: schemaReviewDetails(of: plan.statements, on: bound), session: bound,
            partialNote: { progress.note }, keepsPart: { progress.isPartial }, step: { progress.step }
        ) { [weak self] authorization in
            guard let self, self.session?.id == bound.id else { return L("No connection") }
            // The connection can be closed until the run ends.
            let names = self.annotationTarget(in: plan.database), transaction = self.transaction
            var failure: (any Error)?
            progress.step = nil
            progress.canBeRolledBack = false
            do {
                _ = try await plan.run(on: bound, authorization: authorization) { step in
                    await MainActor.run {
                        progress.step = step
                        // Asked while the run has the connection. A ROLLBACK
                        // that waits behind it can be done before it returns.
                        if transaction.isActive { progress.canBeRolledBack = true }
                    }
                }
            } catch {
                failure = error
            }
            let outcome = plan.outcome(endedBy: failure)
            if !outcome.saved.isEmpty {
                await self.follow(outcome.saved, on: bound, names, canBeRolledBack: progress.canBeRolledBack)
                onApplied(outcome.saved, progress.canBeRolledBack)
            }
            if !outcome.saved.isEmpty || !outcome.unknown.isEmpty, self.session?.id == bound.id {
                self.refreshSchema(harvestReason: .ownDDL)
            }
            guard let failure else {
                close()
                return nil
            }
            progress.isPartial = !outcome.saved.isEmpty || !outcome.unknown.isEmpty
            progress.note = CommentText.partial(outcome)
            return CommentText.failure(failure, outcome)
        }
    }

    // MARK: Names beside the comments

    /// A comment written from here is no reason to ask whether a name is still
    /// right. Those written in a transaction of the person wait for its end.
    func follow(_ saved: [CommentEdit], on bound: Session, _ names: AnnotationTarget?, canBeRolledBack: Bool) async {
        guard let names else { return }
        guard canBeRolledBack else { return await note(saved, names) }
        uncommittedChanges.append(UncommittedChange(session: bound, names: names, kind: .comments(saved)))
        // It can be over already, and then nothing else would ask.
        noteCommittedChanges()
    }

    func note(_ saved: [CommentEdit], _ target: AnnotationTarget) async {
        guard !saved.isEmpty, let open = await openAnnotations(target, exactly: false) else { return }
        let comments = saved.map { ($0.place, $0.new) }
        do {
            try await offMainActor { try open.names.noteComments(comments) }
            noteAnnotationsChanged()
        } catch {
            quickActionError = L("The comment was saved, but BerryDB could not note that for the names and descriptions: \(error.localizedDescription)")
        }
    }

    // MARK: On the page of a table

    /// Opens the field for the comment of the object, or of one of its
    /// columns.
    func editComment(ofColumn column: String?, on state: ObjectTabState) {
        // The sheet of another window can hold a text that is not saved.
        guard !bringsAnnotationSheetToFront() else { return state.say(CommentText.otherSheetIsOpen, isFailure: true) }
        guard let reader = objectReader() else { return }
        let object = state.object
        let work = CommentDraft.Work(
            read: {
                // On the connection where the statement will run, which sees
                // what its open transaction has changed.
                let rules = try await reader.rules(object.ref, .inTransaction)
                return column.map { ObjectTabState.comment(ofColumn: $0, in: rules) } ?? ObjectTabState.comment(in: rules)
            },
            review: { [weak self, weak state] draft in
                let edit = CommentEdit(object, column: column, old: draft.former, new: draft.wanted)
                try await self?.reviewComment(edit, from: draft) { [weak state] isFinal in
                    state?.say(CommentText.saved(isFinal: isFinal))
                }
            }
        )
        annotationSheet = .comment(CommentDraft(place: CommentText.place(CommentEdit(object, column: column)), session: session, work: work))
    }
}
