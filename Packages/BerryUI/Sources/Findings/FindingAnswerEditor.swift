import AppKit
import BerryGraph
import BerryStore
import Observation

/// What a person decides about one relationship, as they saw it.
struct RelationshipChoice: Sendable {
    let decision: RelationshipDecisions.Decision
    let subject: RelationshipSubject
    /// Whether it was confirmed there. Nil where nothing was decided that
    /// counts.
    let wasConfirmed: Bool?
    /// What a confirmation takes the place of.
    let replaces: SchemaAnnotation?

    init(_ decision: RelationshipDecisions.Decision, _ subject: RelationshipSubject, in known: RelationshipDecisions?) {
        self.decision = decision
        self.subject = subject
        wasConfirmed = known?.standing(subject)?.isConfirmed
        replaces = known?.replaced(by: subject)
    }

    /// False when another window decided meanwhile. What the person does not
    /// see is not replaced.
    func isStill(in known: RelationshipDecisions) -> Bool {
        let now = RelationshipChoice(decision, subject, in: known)
        return now.wasConfirmed == wasConfirmed && (decision != .confirm || now.replaces?.value == replaces?.value)
    }
}

/// What a person writes about findings: an answer, or why nothing needs to be
/// done. Also what they decide about a relationship. The window keeps it with
/// the list, since the view is gone while another tab is in front.
@MainActor @Observable
final class FindingAnswerEditor {
    /// The texts that were changed since the person saw them, which are not
    /// saved, and what undoes the others.
    typealias Saved = (conflicts: [AnnotationMerge.Conflict], steps: [SchemaAnnotations.Reversal])

    struct Work {
        /// Saves one text for each of the findings, which are of one check.
        var save: @MainActor (Draft) async throws -> Saved = { _ in ([], []) }
        /// Returns how many decisions were changed meanwhile, and stay.
        var decide: @MainActor (RelationshipChoice) async throws -> (staying: Int, steps: [SchemaAnnotations.Reversal]) = { _ in (0, []) }
        /// Undoes a save. Returns how many texts were changed since, and stay.
        var putBack: @MainActor ([SchemaAnnotations.Reversal]) async throws -> Int = { _ in 0 }
        /// Returns the text that was changed meanwhile, and stays.
        var reopen: @MainActor (FindingsReport.Item) async throws -> [AnnotationMerge.Conflict] = { _ in [] }
        /// Returns how many texts stay because the finding has one.
        var move: @MainActor (SchemaAnnotation, Finding) async throws -> Int = { _, _ in 0 }
        /// Returns how many texts were changed meanwhile, and stay.
        var delete: @MainActor (SchemaAnnotation) async throws -> Int = { _ in 0 }
        /// As in `AnnotationEditor.Work`.
        var author: @MainActor () -> String?? = { nil }
        var changeAuthor: @MainActor () -> Void = {}
    }

    struct Draft: Sendable {
        /// As they were when the person began. Several get the same reason.
        let items: [FindingsReport.Item]
        fileprivate(set) var setsAside: Bool
        /// What the person saw there before. Nil for several findings, which
        /// have no text then.
        fileprivate(set) var seen: SchemaAnnotation?
        var text: String
        /// It is in the store, and the list does not have it yet.
        fileprivate(set) var isSaved = false

        init(_ items: [FindingsReport.Item], setsAside: Bool) {
            self.items = items
            self.setsAside = setsAside
            seen = items.count == 1 ? items[0].answer?.entry : nil
            text = seen?.value ?? ""
        }

        /// Where it is typed.
        var row: FindingsModel.RowID? {
            items.first.map { items.count == 1 ? .finding($0.id) : .check($0.finding.check) }
        }

        var state: SchemaAnnotation.State { setsAside ? .dismissed : .confirmed }
        var words: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        /// Whether something would be lost with it.
        var isTyped: Bool { !isSaved && !words.isEmpty && words != seen?.value }
        /// The same words can be meant as the other of the two, and those that
        /// were written for another server can hold here as well.
        var canSave: Bool {
            !isSaved && !words.isEmpty && (words != seen?.value || state != seen?.state || seen?.isFromElsewhere == true)
        }

        /// Leaves out what was saved just now, whose texts the items do not
        /// have. Nil when nothing is left.
        fileprivate func without(_ saved: [FindingsReport.Item]) -> Draft? {
            let known = Set(saved.map(\.id)), rest = items.filter { !known.contains($0.id) }
            guard rest.count < items.count else { return self }
            return rest.isEmpty ? nil : Draft(rest, setsAside: setsAside)
        }
    }

    /// What the last save did, with the way back.
    struct Done: Identifiable {
        let id = UUID()
        let setsAside: Bool
        /// Nil for a text.
        let decision: RelationshipDecisions.Decision?
        fileprivate let steps: [SchemaAnnotations.Reversal]

        fileprivate init?(
            _ steps: [SchemaAnnotations.Reversal], setsAside: Bool = false, decision: RelationshipDecisions.Decision? = nil
        ) {
            guard !steps.isEmpty else { return nil }
            self.steps = steps
            self.setsAside = setsAside
            self.decision = decision
        }

        var count: Int { steps.count }
    }

    /// What a step leaves for the top of the list.
    private struct Outcome {
        var note: String?
        var done: Done?
    }

    private(set) var draft: Draft? {
        didSet { if draft?.row != draftRow { draftRow = draft?.row } }
    }
    /// The row that the field is in. It stays while a person types, so that
    /// the list can ask for it without being made anew for each letter.
    private(set) var draftRow: FindingsModel.RowID?
    /// Moves when a person is done with the field: the text was saved, or the
    /// field was closed by hand. A field that goes later, with the list read
    /// again or another connection, does not count, since by then the person
    /// can be typing elsewhere.
    private(set) var timesDone = 0
    /// Moves when the field that is open is asked for once more, while the
    /// keyboard is elsewhere.
    private(set) var timesAskedFor = 0
    /// The filter, the search and a new reading can all move the field.
    @ObservationIgnored var keyboard = TypedTextField.Keyboard.elsewhere
    var text: String {
        get { draft?.text ?? "" }
        set {
            guard newValue != draft?.text else { return }
            draft?.text = newValue
            failure = nil
        }
    }
    private(set) var isSaving = false
    /// Why the draft was not saved.
    private(set) var failure: String?
    /// What another window made of the text that is being changed.
    private(set) var conflict: AnnotationMerge.Conflict?
    /// What was typed where the person took the text of another window
    /// instead, one for each finding.
    private(set) var typedBefore: [Draft] = []
    /// What the last step left undone, for the top of the list.
    private(set) var note: String?
    private(set) var done: Done?

    @ObservationIgnored let work: Work
    /// Brings the row of a field that opens in sight.
    @ObservationIgnored var onOpen: @MainActor (FindingsModel.RowID) -> Void = { _ in }
    /// Hears of a decision before it is saved.
    @ObservationIgnored var onDecide: @MainActor (RelationshipChoice) -> Void = { _ in }
    @ObservationIgnored private(set) var saving: Task<Void, Never>?

    init(work: Work = Work()) { self.work = work }

    // MARK: Typing

    /// Opens the field. What is typed elsewhere is saved first, and stays open
    /// when it could not be. What is typed for the same findings stays, and is
    /// meant as what was asked for last.
    func write(about items: [FindingsReport.Item], setsAside: Bool) {
        guard !isSaving, !items.isEmpty else { return }
        let next = Draft(items, setsAside: setsAside)
        if let row = next.row, row == draft?.row {
            if draft?.isSaved == false {
                draft?.setsAside = setsAside
                if !isTypingHere {
                    timesAskedFor += 1
                    keyboard = .askedFor
                }
            }
            onOpen(row)
        } else if isUnsettled {
            save(then: next)
        } else {
            open(next)
        }
    }

    /// The menu of a row leaves the keyboard in the field.
    private var isTypingHere: Bool { keyboard == .here && keyWindow()?.isTyping(inList: true) == true }

    /// A process of tests has no key window.
    @ObservationIgnored var keyWindow: () -> NSWindow? = { NSApp.keyWindow }

    /// Whether something would be lost with the field. The same words with
    /// another meaning can be the last copy of them, once another window has
    /// changed the text.
    private var isUnsettled: Bool {
        guard let draft else { return false }
        return draft.isTyped || (conflict != nil && draft.canSave)
    }

    private func close() {
        open(nil)
        timesDone += 1
    }

    private func open(_ next: Draft?) {
        (draft, failure, conflict) = (next, nil, nil)
        keyboard = next == nil ? .elsewhere : .askedFor
        if let row = next?.row { onOpen(row) }
    }

    func drop() {
        guard !isSaving else { return }
        close()
    }

    /// Also when it is being saved and is not in the store yet.
    func discard() {
        saving?.cancel()
        open(nil)
        (typedBefore, note, done) = ([], nil, nil)
    }

    /// Closes the field where there is nothing to save.
    func save() {
        guard let draft, !draft.isSaved, !isSaving else { return }
        if draft.canSave {
            save(then: nil)
        } else if draft.words.isEmpty {
            failure = FindingsText.empty(draft)
        } else {
            close()
        }
    }

    private func save(then next: Draft?) {
        guard let draft, draft.canSave, !isSaving else { return }
        failure = nil
        run { [self] in
            let saved: Saved
            do {
                saved = try await work.save(draft)
            } catch let error where !(error is CancellationError) {
                try Task.checkCancellation()
                failure = AnnotationScreenText.failure(error)
                // The field can be out of sight.
                return Outcome(note: next == nil ? nil : failure, done: done)
            }
            // Discarded meanwhile.
            try Task.checkCancellation()
            if draft.items.count == 1, let first = saved.conflicts.first {
                conflict = first
                return Outcome(note: next == nil ? nil : Self.left(saved.conflicts.count), done: done)
            }
            forgetTyped(draft)
            if let next = next?.without(draft.items) {
                open(next)
            } else {
                self.draft?.isSaved = true
                timesDone += 1
            }
            return Self.outcome(of: saved, setsAside: draft.setsAside)
        }
    }

    /// The list was read again, or could not be: either way it is as new as it
    /// gets.
    func listWasRead() {
        if draft?.isSaved == true { open(nil) }
    }

    /// Leaves what the other window wrote. What was typed can be brought back.
    func takeOther() {
        guard let conflict, !isSaving, var typed = draft else { return }
        typed.seen = conflict.mine
        forgetTyped(typed)
        if typed.isTyped { typedBefore.append(typed) }
        close()
    }

    var canBringBack: Bool { !isSaving && !isUnsettled }

    /// Opens the field again with what was typed for it.
    ///
    /// - Parameter item: the finding as it is now, nil when it is gone.
    func bringBack(_ typed: Draft, to item: FindingsReport.Item?) {
        guard canBringBack else { return }
        forgetTyped(typed)
        var next = item.map { Draft([$0], setsAside: typed.setsAside) } ?? typed
        next.text = typed.text
        open(next)
    }

    func forgetTyped(_ typed: Draft) { typedBefore.removeAll { $0.row == typed.row } }

    /// Writes what was typed over it, now that the person has seen it.
    func replaceOther() {
        guard let conflict, !isSaving else { return }
        draft?.seen = conflict.mine
        self.conflict = nil
        // The same words need no second author.
        if draft?.canSave == true { save() } else { close() }
    }

    func forgetNote() { note = nil }

    // MARK: Taking it back

    func forgetDone() { done = nil }

    /// Not while something is typed: it can be about one of these texts.
    var canUndo: Bool { !isSaving && !isUnsettled }

    func undo() {
        guard let done, canUndo else { return }
        run { [self] in
            let staying = try await work.putBack(done.steps)
            try Task.checkCancellation()
            if draft != nil { close() }
            return Outcome(note: staying > 0 ? L("Texts that stay, because another window changed them meanwhile: \(staying)") : nil)
        }
    }

    // MARK: Before the tab closes

    /// Names what is typed and not saved. Nil for nothing.
    var unsaved: String? {
        guard let draft, isUnsettled, let title = FindingsText.subject(of: draft) else { return nil }
        return draft.setsAside ? L("Reason to set aside: \(title)") : L("Answer: \(title)")
    }

    /// False when it could not be saved, which stands beside it.
    func saveAndWait() async -> Bool {
        save()
        await saving?.value
        return unsaved == nil
    }

    // MARK: What is there already

    /// The answer was given for something else or for another server, and
    /// still holds.
    func keep(_ item: FindingsReport.Item) {
        guard let answer = item.answer, answer.status != .suggested || answer.isFromElsewhere else { return }
        let same = Draft([item], setsAside: answer.entry.state == .dismissed)
        run { [work] in Self.outcome(of: try await work.save(same), setsAside: same.setsAside) }
    }

    /// Written at once, with the way back.
    func decide(_ choice: RelationshipChoice) {
        guard !isSaving else { return }
        onDecide(choice)
        run { [work] in
            let saved = try await work.decide(choice)
            return Outcome(note: Self.left(saved.staying), done: Done(saved.steps, decision: choice.decision))
        }
    }

    func reopen(_ item: FindingsReport.Item) {
        run { [work] in Outcome(note: Self.left(try await work.reopen(item).count)) }
    }

    func move(_ entry: SchemaAnnotation, to finding: Finding) {
        run { [work] in
            let staying = try await work.move(entry, finding)
            return Outcome(note: staying > 0 ? L("Texts that stay, because their new place has one already: \(staying)") : nil)
        }
    }

    func delete(_ entry: SchemaAnnotation) {
        run { [work] in Outcome(note: Self.left(try await work.delete(entry))) }
    }

    private static func left(_ count: Int) -> String? { count > 0 ? AnnotationScreenText.changedMeanwhile(count) : nil }

    private static func outcome(of saved: Saved, setsAside: Bool) -> Outcome {
        Outcome(note: left(saved.conflicts.count), done: Done(saved.steps, setsAside: setsAside))
    }

    /// A step that fails leaves the way back from the one before it.
    private func run(_ step: @escaping @MainActor () async throws -> Outcome) {
        guard !isSaving else { return }
        isSaving = true
        note = nil
        saving = Task {
            defer { isSaving = false }
            var outcome = Outcome(done: done)
            do {
                outcome = try await step()
            } catch is CancellationError {
                // Discarded.
            } catch {
                outcome.note = AnnotationScreenText.failure(error)
            }
            // It can be another connection by now.
            guard !Task.isCancelled else { return }
            (note, done) = (outcome.note, outcome.done)
        }
    }
}
