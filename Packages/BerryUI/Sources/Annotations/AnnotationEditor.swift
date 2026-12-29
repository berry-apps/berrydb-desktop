import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Observation

/// The names and descriptions that people gave one table or view and its
/// columns, and the one that is being typed.
@MainActor @Observable
final class AnnotationEditor {
    typealias Place = SchemaAnnotation.Place
    typealias Field = SchemaAnnotation.Field
    typealias Edit = SchemaAnnotations.Edit

    /// One text on the page.
    struct Spot: Hashable, Sendable {
        /// Nil for the table or view itself.
        let column: String?
        let field: Field
        /// The column was removed from here. Another one can have its name.
        var isGone = false

        static let fields: [Field] = [.displayName, .description]
    }

    struct Item: Identifiable {
        let spot: Spot
        let entry: SchemaAnnotation

        var id: Spot { spot }
    }

    /// Names of another database that the connection opened before.
    struct Offer: Equatable, Sendable {
        let database: String
        let count: Int
    }

    struct Work {
        /// Nil where no names can be kept, as for a connection that is not
        /// saved.
        var read: @MainActor () async throws -> ObjectAnnotations? = { nil }
        /// Returns those that were changed since the person saw them. They are
        /// not saved.
        var save: @MainActor ([Edit], [Place: AnnotationFacts]) async throws -> [AnnotationMerge.Conflict] = { _, _ in [] }
        /// Moves with every change of a name in any window.
        var revision: @MainActor () -> Int = { 0 }
        /// Whether the names come only with the end of a transaction in which
        /// the table, or a column of it, was renamed.
        var waits: @MainActor () -> Bool = { false }
        /// The name beside a confirmation. The outer nil says that nobody was
        /// asked for it yet.
        var author: @MainActor () -> String?? = { nil }
        var changeAuthor: @MainActor () -> Void = {}
        var offer: @MainActor () -> Offer? = { nil }
        var reviewOffer: @MainActor () -> Void = {}
        var declineOffer: @MainActor () -> Void = {}
        /// Whether the person has seen enough of the notice about another
        /// place, on whichever page.
        var hidesPlaceNotice: @MainActor () -> Bool = { false }
        var hidePlaceNotice: @MainActor () -> Void = {}
        /// Lets the person choose what a text belongs to.
        var move: @MainActor (Item) -> Void = { _ in }
    }

    enum Standing: Equatable {
        case confirmed
        /// By nobody confirmed yet.
        case suggested
        /// None of the facts seen at the confirmation can be read now.
        case notChecked
        case outdated(Set<AnnotationFacts.Fact>)
        /// A state of a later version of the app.
        case other
    }

    struct Draft: Equatable {
        fileprivate(set) var spot: Spot
        /// Nil where there was no text.
        fileprivate(set) var former: String?
        var text: String
    }

    let key: SchemaObjectKey
    /// Whose types and views they are. MySQL stands for MariaDB too: the facts
    /// of both are compared alike.
    private let engine: SchemaSnapshot.Engine
    /// Nil until they are read, and where none can be kept.
    private(set) var found: ObjectAnnotations?
    /// Why they could not be read.
    private(set) var failure: String?
    /// Whether every text that is missing can be added.
    private(set) var isNaming = false
    var draft: Draft? {
        didSet { if draft?.text != oldValue?.text { refusal = nil } }
    }
    /// The page may close with what is being done to the table, or its names
    /// are still on their way, so nothing can be typed.
    var isHeld: Bool { holds > 0 || isWaiting }
    /// A text that is saved now would take the place of the one that follows.
    var isWaiting: Bool { work.waits() }
    /// Counted, as two runs can be about one table.
    private var holds = 0
    private(set) var isSaving = false
    /// Why the last text was not saved. That the names wait is said no longer
    /// than they do.
    var savingFailure: String? { refusal == AnnotationScreenText.waiting && !isWaiting ? nil : refusal }
    private var refusal: String?
    /// What another window made of the text that is being changed, with the
    /// text that was typed.
    private(set) var conflict: AnnotationMerge.Conflict?
    /// What was typed where the person took the text of another window
    /// instead, one for each text.
    private(set) var setAside: [Draft] = []
    /// The texts of one place that the person is asked about before they are
    /// deleted.
    private(set) var deleting: [Item] = []

    @ObservationIgnored let work: Work
    /// What the page knows of the table. The rules are nil unless they were
    /// read with it.
    @ObservationIgnored var structure: @MainActor () -> (detail: TableDetail, rules: TableRules?)? = { nil }
    /// Tells it at the bottom of the tab.
    @ObservationIgnored var say: @MainActor (_ text: String, _ isFailure: Bool) -> Void = { _, _ in }
    @ObservationIgnored private(set) var saving: Task<Void, Never>?
    /// Counts the readings, and tells which one is shown.
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var shownTurn = 0

    init(_ object: SchemaObject, on engine: SchemaSnapshot.Engine, work: Work = Work()) {
        key = SchemaObjectKey(object)
        self.engine = engine
        self.work = work
    }

    // MARK: Reading

    func load() async {
        turn += 1
        let turn = turn
        do {
            let found = try await work.read()
            // Also one that a later reading has overtaken: whoever saved a
            // text waits for this one to show it.
            guard turn > shownTurn else { return }
            shownTurn = turn
            self.found = found
            failure = nil
        } catch {
            guard turn == self.turn, !(error is CancellationError) else { return }
            failure = AnnotationScreenText.failure(error)
        }
    }

    var isAvailable: Bool { found != nil }

    func entry(_ spot: Spot) -> SchemaAnnotation? { found?[spot.column, spot.field] }

    func entries(of column: String?) -> [Item] {
        Spot.fields.compactMap { field in
            let spot = Spot(column: column, field: field)
            return entry(spot).map { Item(spot: spot, entry: $0) }
        }
    }

    /// Those that a person wrote for an earlier table or column of this name.
    /// What one of them belongs to, the others do too.
    func doubts(of column: String?) -> [Item] {
        entries(of: column).filter { $0.entry.state == .suggested && $0.entry.source == .person }
    }

    // MARK: Whether they still fit

    func standing(of entry: SchemaAnnotation, at column: String?) -> Standing {
        switch entry.state {
        case .suggested: return .suggested
        case .confirmed: break
        default: return .other
        }
        guard let seen = entry.seen, let changed = facts(of: column)?.changed(since: seen, engine: engine) else { return .notChecked }
        return changed.isEmpty ? .confirmed : .outdated(changed)
    }

    /// What changed since one of the texts of a place was confirmed.
    func changes(of column: String?) -> Set<AnnotationFacts.Fact> {
        entries(of: column).reduce(into: []) { all, item in
            if case .outdated(let changed) = standing(of: item.entry, at: column) { all.formUnion(changed) }
        }
    }

    /// Whether a text has the mark of a confirmed one. Not while something has
    /// changed since, which is said and asked about below it.
    func showsConfirmed(_ entry: SchemaAnnotation, at column: String?) -> Bool {
        switch standing(of: entry, at: column) {
        case .confirmed, .notChecked: true
        default: false
        }
    }

    /// What to know beside that mark, nil when the text is known to fit.
    func note(on entry: SchemaAnnotation, at column: String?) -> String? {
        standing(of: entry, at: column) == .notChecked ? AnnotationScreenText.standingNotKnown : nil
    }

    /// The words for it. The entries are of one place, and can have been
    /// confirmed for different things.
    func whatChanged(since entries: [SchemaAnnotation], at column: String?) -> String {
        var changed: Set<AnnotationFacts.Fact> = [], seen: [AnnotationFacts] = []
        for entry in entries {
            guard case .outdated(let facts) = standing(of: entry, at: column) else { continue }
            changed.formUnion(facts)
            if let then = entry.seen { seen.append(then) }
        }
        return AnnotationScreenText.changed(changed, from: seen, to: facts(of: column))
    }

    private func facts(of column: String?) -> AnnotationFacts? {
        guard let (detail, rules) = structure() else { return nil }
        var facts = AnnotationFacts(detail, rules, column: column, on: engine)
        // Without the rules nothing else says that it is a view, which has no
        // primary key that could change.
        if column == nil, key.kind == SchemaObjectKind.view.rawValue { facts.primaryKey = nil }
        return facts
    }

    /// Those that were written while the connection led to another server or
    /// file, for what is in the table now. A suggestion is not among them: the
    /// page asks about it where it stands.
    var fromElsewhere: [Item] {
        guard let found, found.hasSomeFromElsewhere, let detail = structure()?.detail else { return [] }
        let columns: [String?] = [nil] + detail.columns.map(\.name)
        return columns.flatMap { column in
            entries(of: column).filter { $0.entry.state != .suggested && $0.entry.isFromElsewhere }
        }
    }

    var showsPlaceNotice: Bool { !work.hidesPlaceNotice() && !fromElsewhere.isEmpty }

    // MARK: Typing

    /// Until `release`, once for each call.
    func hold() { holds += 1 }

    func release() { holds -= 1 }

    /// Whether something was typed that is not saved.
    var hasUnsavedText: Bool {
        draft.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) != ($0.former ?? "") } ?? false
    }

    /// The column of the text that is typed, when the table has no such
    /// column, or not yet: it was dropped, or got its name just now.
    var strayColumn: String? { strayColumn(of: draft?.spot) }

    func strayColumn(of spot: Spot?) -> String? {
        guard let spot, let column = spot.column else { return nil }
        guard !spot.isGone else { return column }
        guard let detail = structure()?.detail else { return nil }
        return detail.columns.contains { $0.name == column } ? nil : column
    }

    /// Goes on with what is typed on the page that the table had under its
    /// former name.
    func take(draftOf former: AnnotationEditor) {
        (isNaming, draft, conflict, setAside) = (former.isNaming, former.draft, former.conflict, former.setAside)
    }

    /// Takes the text along to the new name of its column. `newName` returns
    /// nil for a column that is gone, and what is typed for it stays to be
    /// copied.
    func followColumns(_ newName: (String) -> String?) {
        func new(_ spot: Spot?) -> Spot? {
            guard let spot, let column = spot.column, !spot.isGone else { return nil }
            let name = newName(column)
            return name == column ? nil : Spot(column: name ?? column, field: spot.field, isGone: name == nil)
        }
        for place in setAside.indices {
            if let spot = new(setAside[place].spot) { setAside[place].spot = spot }
        }
        guard let spot = new(draft?.spot) else { return }
        guard !spot.isGone || hasUnsavedText else { return open(nil) }
        draft?.spot = spot
    }

    /// Shows where a text is missing, and ends it again.
    func toggleNaming() {
        guard !isHeld else { return }
        isNaming.toggle()
        if !isNaming { save() }
    }

    /// Opens a text where it stands. One that is typed elsewhere is saved
    /// first, and stays open when it could not be.
    func edit(_ spot: Spot) {
        guard !isHeld, draft?.spot != spot else { return }
        if hasUnsavedText { save(andEdit: spot) } else { open(spot) }
    }

    private func open(_ spot: Spot?) {
        refusal = nil
        conflict = nil
        draft = spot.map { spot in
            let value = entry(spot)?.value
            return Draft(spot: spot, former: value, text: value ?? "")
        }
    }

    func drop() {
        guard !isSaving else { return }
        open(nil)
    }

    /// Drops what is typed for good, also when it is being saved and is not in
    /// the store yet.
    func discard() {
        if isSaving { saving?.cancel() }
        open(nil)
    }

    func save(andEdit next: Spot? = nil) {
        guard let draft, !isSaving else { return }
        guard hasUnsavedText else { return open(next) }
        guard !isWaiting else {
            refusal = AnnotationScreenText.waiting
            return
        }
        if draft.spot.isGone, let column = draft.spot.column {
            refusal = AnnotationScreenText.removed(column)
            return
        }
        isSaving = true
        refusal = nil
        saving = Task {
            defer { isSaving = false }
            do {
                let conflicts = try await send([edit(of: draft.spot, to: draft.text, from: draft.former)])
                if let first = conflicts.first {
                    conflict = first
                } else {
                    forgetTyped(at: draft.spot)
                    open(next)
                }
            } catch is CancellationError {
                // Discarded.
            } catch {
                refusal = AnnotationScreenText.failure(error)
            }
        }
    }

    /// Saves the text and opens the one after it, in the order of the page.
    /// While names are typed, a missing one is opened too.
    func goOn() {
        guard !isHeld, conflict == nil else { return }
        save(andEdit: next)
    }

    /// Nil after the last one.
    private var next: Spot? {
        guard let spot = draft?.spot else { return nil }
        // Without the columns there are still the two texts of the table.
        let known = structure()?.detail.columns ?? []
        let columns: [String?] = [nil] + known.filter { !$0.name.isEmpty }.map(\.name)
        let spots = columns.flatMap { column in Spot.fields.map { Spot(column: column, field: $0) } }
        guard let place = spots.firstIndex(of: spot) else { return nil }
        return spots[(place + 1)...].first { isNaming || entry($0) != nil }
    }

    /// Leaves what the other window wrote. What was typed can be brought back.
    func takeOther() {
        guard conflict != nil, !isSaving, let draft else { return }
        forgetTyped(at: draft.spot)
        setAside.append(draft)
        open(nil)
    }

    var canBringBack: Bool { !isHeld && !isSaving && !hasUnsavedText }

    /// Opens the text again with what was typed for it.
    func bringBack(_ typed: Draft) {
        guard canBringBack else { return }
        forgetTyped(at: typed.spot)
        open(typed.spot)
        draft?.text = typed.text
    }

    func forgetTyped(at spot: Spot) { setAside.removeAll { $0.spot == spot } }

    /// Writes what was typed over it, now that the person has seen it.
    func replaceOther() {
        guard let conflict else { return }
        draft?.former = conflict.mine?.value
        self.conflict = nil
        // The same words need no second author.
        if hasUnsavedText { save() } else { open(nil) }
    }

    // MARK: Confirming what is there

    /// The texts of a place that no longer match what was seen are confirmed
    /// as they are.
    func confirmAgain(_ column: String?) {
        confirm(entries(of: column).filter { item in
            if case .outdated = standing(of: item.entry, at: column) { true } else { false }
        })
    }

    /// Also makes a suggestion a person's own.
    func confirm(_ items: [Item]) {
        write(items.map { edit(of: $0.spot, to: $0.entry.value, from: $0.entry.value) })
    }

    /// Asks first: a text of a person cannot be brought back.
    func askToDelete(_ items: [Item]) { deleting = items }

    func stopDeleting() { deleting = [] }

    /// After the question. A text that was changed meanwhile stays.
    func delete(_ items: [Item]) {
        deleting = []
        write(items.map { edit(of: $0.spot, to: "", from: $0.entry.value) })
    }

    private func write(_ edits: [Edit]) {
        guard !edits.isEmpty, !isSaving, !isWaiting else { return }
        isSaving = true
        saving = Task {
            defer { isSaving = false }
            do {
                let conflicts = try await send(edits)
                if !conflicts.isEmpty { say(AnnotationScreenText.changedMeanwhile(conflicts.count), true) }
            } catch {
                say(AnnotationScreenText.failure(error), true)
            }
        }
    }

    private func edit(of spot: Spot, to value: String, from former: String?) -> Edit {
        Edit(
            place: Place(object: key, column: spot.column), field: spot.field,
            value: value.trimmingCharacters(in: .whitespacesAndNewlines), former: former
        )
    }

    private func send(_ edits: [Edit]) async throws -> [AnnotationMerge.Conflict] {
        var seen: [Place: AnnotationFacts] = [:]
        for place in Set(edits.map(\.place)) { seen[place] = facts(of: place.column) }
        let conflicts = try await work.save(edits, seen)
        await load()
        return conflicts
    }
}
