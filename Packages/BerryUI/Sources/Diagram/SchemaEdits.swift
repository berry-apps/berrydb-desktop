import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// The changes that somebody plans for the tables of one database and has not
/// applied. Its diagrams draw and list them. A designer that is open on one
/// of the tables holds the same draft, so there are never two versions of a
/// table that overwrite each other.
@MainActor
@Observable
final class SchemaEdits {
    static let undoLimit = 100

    let database: String?
    let driver: DriverID
    /// Where the connection went when the first change was planned.
    var server: PlannedServer?
    /// Every table that a designer or a diagram of the database took up, also
    /// one that nothing is planned for yet.
    private(set) var drafts: [TableDesignDraft] = []
    /// By the id of their design.
    private(set) var dropped: Set<UUID> = []
    /// Those of `dropped` whose removal was confirmed by name.
    private(set) var acknowledged: Set<UUID> = []
    /// What the last review found to be different on the server.
    var conflicts: [SchemaConflict] = []
    /// Why the last attempt to change or to review did nothing.
    var failure: String?
    /// While tables are read again for a review, or after a run.
    var isChecking = false
    /// Statements ran, and the tables were not read again since. The next
    /// review does so before anything has to be confirmed.
    var isUnread = false
    /// How many tables the running command has read and has to read. Nil
    /// while none runs.
    var reading: (done: Int, total: Int)?
    /// Whether it takes long enough to be shown.
    private(set) var isReadingSlow = false
    @ObservationIgnored private var command: Task<Void, Never>?
    /// The diagrams that were open when the connection was lost, each with the
    /// new tables that were made on it.
    @ObservationIgnored var diagrams: [(subject: DiagramSubject, made: Set<UUID>)] = []

    /// The steps to undo, and those that were undone.
    private(set) var done: [Step] = []
    private(set) var undone: [Step] = []
    /// How it looked after the last step. What is typed in a designer makes
    /// none, so what there is now can differ by that.
    @ObservationIgnored private var settled = Snapshot()
    /// New tables, also those that only a step brings back: a designer that
    /// shows one goes on with the same draft.
    @ObservationIgnored private var made: [UUID: TableDesignDraft] = [:]

    /// The tables with something planned.
    struct Snapshot: Equatable {
        var designs: [UUID: TableDesign] = [:]
        var dropped: Set<UUID> = []
        /// The new ones, in the order they were made.
        var new: [UUID] = []
    }

    struct Step {
        /// What undoing or redoing it goes to.
        var snapshot: Snapshot
        /// Tells whether it was made before or after a step of another list.
        let stamp: Int
    }

    init(database: String?, driver: DriverID, server: PlannedServer? = nil) {
        self.database = database
        self.driver = driver
        self.server = server
    }

    // MARK: What is planned

    var original: SchemaDesign { SchemaDesign(tables: drafts.filter { !$0.createsTable }.map(\.original)) }

    /// Without the rows of a designer that were added and left empty.
    var edited: SchemaDesign { SchemaDesign(tables: drafts.map(\.planned), dropped: dropped) }

    var hasEdits: Bool { !dropped.isEmpty || drafts.contains { $0.createsTable || $0.hasEdits } }

    /// What the diagrams of the database draw. Nil when there is nothing.
    var plan: DiagramPlan? { hasEdits ? DiagramPlan(original: original, edited: edited, driver: driver) : nil }

    /// Of the tables with edits. The others need not be read again before the
    /// statements run.
    var alteration: TableAlteration {
        let ids = Set(DesignEditDiff.edits(original: original, edited: edited, driver: driver).keys)
        return TableAlteration(
            original: SchemaDesign(tables: original.tables.filter { ids.contains($0.id) }),
            edited: SchemaDesign(tables: edited.tables.filter { ids.contains($0.id) && !dropped.contains($0.id) }, dropped: dropped),
            driver: driver
        )
    }

    /// The tables with edits, each with what holds them back.
    var tables: [PlannedTable] {
        guard hasEdits else { return [] }
        let (before, after) = (original, edited)
        let edits = DesignEditDiff.edits(original: before, edited: after, driver: driver)
        let blocked = DesignEditDiff.blocked(original: before, edited: after, driver: driver)
        return drafts.compactMap { draft -> PlannedTable? in
            let own = edits[draft.id] ?? []
            let stopped = blocked[draft.id] ?? []
            guard !own.isEmpty || !stopped.isEmpty else { return nil }
            let isRemoved = dropped.contains(draft.id)
            let needed = isRemoved || draft.createsTable ? AlterationReview() : ticks(for: draft)
            return PlannedTable(
                id: draft.id, name: isRemoved ? draft.original.name : draft.design.name, draft: draft, isRemoved: isRemoved,
                edits: own, blocked: stopped, errors: isRemoved ? [] : draft.planned.validationErrors, review: needed
            )
        }
    }

    /// Whether every table and column that goes was confirmed, every
    /// conversion too, and nothing is planned that cannot be done.
    func allowsReview(of tables: [PlannedTable]) -> Bool {
        !tables.isEmpty && (isUnread || tables.allSatisfy { table in
            guard table.blocked.isEmpty, table.errors.isEmpty, !table.isRemoved || acknowledged.contains(table.id) else { return false }
            return table.draft.acknowledgedDrops.isSuperset(of: table.review.droppedColumns)
                && table.draft.acknowledgedConversions.isSuperset(of: table.review.convertedColumns)
        })
    }

    /// The columns of one table that have to be ticked.
    private func ticks(for draft: TableDesignDraft) -> AlterationReview {
        AlterationReview(plan: TableAlteration(original: draft.original, edited: draft.planned, driver: driver).plan)
    }

    func draftWith(id: UUID) -> TableDesignDraft? { drafts.first { $0.id == id } }

    /// The draft of a table that is there, by the name it has on the server.
    func draftOf(_ table: TableRef) -> TableDesignDraft? {
        let name = TableRef(database: table.database, name: table.name)
        return drafts.first { !$0.createsTable && $0.original.plainRef == name }
    }

    /// Whether a table among `listed` has the name and keeps it, so that the
    /// table with `id` cannot get it.
    func isTaken(_ name: TableRef, for id: UUID, among listed: Set<TableRef>) -> Bool {
        guard listed.contains(name) else { return false }
        guard let draft = draftOf(name) else { return true }
        return draft.id != id && !dropped.contains(draft.id) && draft.design.plainRef == name
    }

    /// How many edits no designer holds: those of removed tables, and those
    /// that a diagram made, unless one of `designers` shows the table.
    func heldEditCount(besides designers: [TableDesignDraft]) -> Int {
        let held = tables.filter { table in
            table.isRemoved || table.draft.isHeldByDiagram && !designers.contains { $0 === table.draft }
        }
        return held.reduce(0) { $0 + max($1.edits.count, 1) }
    }

    // MARK: Commands that read

    /// Runs one command at a time. A later one takes the place of one that is
    /// still reading, so that no form opens which nobody waits for any more.
    func start(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        stopReading()
        reading = (0, 1)
        let task = Task {
            await body()
            // One that was stopped has left these to the next.
            if !Task.isCancelled { stopReading() }
        }
        command = task
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if command == task { isReadingSlow = true }
        }
        return task
    }

    /// Whatever the server still answers is not used.
    func stopReading() {
        command?.cancel()
        command = nil
        reading = nil
        isReadingSlow = false
    }

    // MARK: Taking tables up

    /// The draft of a table that has just been read. One without edits goes on
    /// with this reading, and one with edits stays as it is.
    func take(_ current: TableDesign) -> TableDesignDraft {
        guard let known = draftOf(current.plainRef) else {
            let new = TableDesignDraft(current)
            drafts.append(new)
            return new
        }
        guard !known.hasEdits, !dropped.contains(known.id) else { return known }
        // With the ids it has: a form that is open names a column by its id.
        rebase(known, onto: current)
        return known
    }

    /// Leaves tables out, with all that was planned for them: it was applied,
    /// or given up with the designer.
    func forget(_ ids: Set<UUID>) {
        drafts.removeAll { ids.contains($0.id) }
        dropped.subtract(ids)
        acknowledged.subtract(ids)
        conflicts.removeAll { ids.contains($0.id) }
        for id in ids { made[id] = nil }
        eachSnapshot { snapshot in
            for id in ids { snapshot.designs[id] = nil }
            snapshot.dropped.subtract(ids)
            snapshot.new.removeAll { ids.contains($0) }
        }
        dropEmptySteps()
    }

    // MARK: Changing

    /// One change, which one undo takes back. The body gets every design as it
    /// is planned, and those of the tables that are there as they are.
    func change(_ body: (_ edited: inout SchemaDesign, _ original: SchemaDesign) -> Void) {
        closeTyping()
        let before = snapshot
        var design = SchemaDesign(tables: drafts.map(\.design), dropped: dropped)
        body(&design, original)
        for table in design.tables {
            if let draft = draftWith(id: table.id) {
                guard draft.design != table else { continue }
                draft.design = table
                draft.isHeldByDiagram = true
            } else {
                drafts.append(newDraft(table))
            }
        }
        let left = Set(design.tables.map(\.id))
        drafts.removeAll { $0.createsTable && !left.contains($0.id) }
        dropped = design.dropped
        failure = nil
        pruneTicks()
        guard snapshot != before else { return }
        add(Step(snapshot: before, stamp: DiagramSteps.next()))
    }

    private func newDraft(_ table: TableDesign) -> TableDesignDraft {
        let draft = made[table.id] ?? TableDesignDraft(table, createsTable: true)
        draft.design = table
        draft.isHeldByDiagram = true
        made[table.id] = draft
        return draft
    }

    func acknowledge(_ table: UUID, _ isTicked: Bool) {
        if isTicked { acknowledged.insert(table) } else { acknowledged.remove(table) }
    }

    /// After a run that stopped: whoever confirmed a removal did so for a plan
    /// that was to run as a whole.
    func clearTicks() {
        acknowledged = []
        for draft in drafts { draft.clearTicks() }
    }

    /// A tick is for what was planned when it was set.
    private func pruneTicks() {
        acknowledged.formIntersection(dropped)
        for draft in drafts where !draft.acknowledgedDrops.isEmpty || !draft.acknowledgedConversions.isEmpty {
            let needed = ticks(for: draft)
            draft.acknowledgedDrops.formIntersection(needed.droppedColumns)
            draft.acknowledgedConversions.formIntersection(needed.convertedColumns)
        }
    }

    // MARK: Undo

    private var snapshot: Snapshot {
        var now = Snapshot()
        for draft in drafts where draft.createsTable || draft.hasEdits { now.designs[draft.id] = draft.design }
        now.dropped = dropped
        now.new = drafts.filter(\.createsTable).map(\.id)
        return now
    }

    private func add(_ step: Step) {
        undone = []
        done = (done + [step]).suffix(Self.undoLimit)
        settled = snapshot
    }

    /// Makes one step of what was typed in the designers since the last one.
    /// Before the first step there is nothing to keep it apart from.
    private func closeTyping() {
        let now = snapshot
        guard now != settled else { return }
        if done.isEmpty, undone.isEmpty {
            settled = now
        } else {
            add(Step(snapshot: settled, stamp: DiagramSteps.next()))
        }
    }

    func undo() {
        closeTyping()
        guard let step = done.popLast() else { return }
        undone.append(Step(snapshot: snapshot, stamp: step.stamp))
        go(to: step.snapshot)
    }

    func redo() {
        closeTyping()
        guard let step = undone.popLast() else { return }
        done.append(Step(snapshot: snapshot, stamp: step.stamp))
        go(to: step.snapshot)
    }

    private func go(to wanted: Snapshot) {
        for draft in drafts where !draft.createsTable {
            let design = wanted.designs[draft.id] ?? draft.original
            if draft.design != design { draft.design = design }
        }
        var new: [TableDesignDraft] = []
        for id in wanted.new {
            if let design = wanted.designs[id] { new.append(newDraft(design)) }
        }
        drafts = drafts.filter { !$0.createsTable } + new
        dropped = wanted.dropped
        settled = snapshot
        failure = nil
        pruneTicks()
    }

    private func eachSnapshot(_ body: (inout Snapshot) -> Void) {
        for index in done.indices { body(&done[index].snapshot) }
        for index in undone.indices { body(&undone[index].snapshot) }
        body(&settled)
    }

    /// Undoing a step that changes nothing any more would look like a key that
    /// does not work.
    private func dropEmptySteps() {
        done = withoutEmpty(done)
        undone = withoutEmpty(undone)
    }

    private func withoutEmpty(_ steps: [Step]) -> [Step] {
        var next = settled
        var kept: [Step] = []
        for step in steps.reversed() where step.snapshot != next {
            kept.append(step)
            next = step.snapshot
        }
        return kept.reversed()
    }

    // MARK: A table that changed on the server

    /// Somebody applied a part of what is planned, or another change of a
    /// designer. A key that is still to come refers to the names of before,
    /// unless it was part of `alteration`: that one means the names that hold
    /// once all of it ran. Following the changes would point it at another
    /// column or table where a name was given on, as when two are swapped.
    func follow(_ changes: [SchemaChange], of alteration: TableAlteration) {
        let settled = alteration.edited.settled(from: alteration.original, driver: alteration.driver)
        let planned = Dictionary(alteration.edited.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let final = Dictionary(settled.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func followed(_ key: ForeignKeyDesign, in design: TableDesign) -> ForeignKeyDesign {
            guard planned[design.id]?.foreignKeys.contains(key) == true,
                  let named = final[design.id]?.foreignKeys.first(where: { $0.id == key.id }),
                  named.pairs.count == key.pairs.count
            else { return key.following(changes, in: design) }
            var key = key
            key.referencedTable = named.referencedTable
            for place in key.pairs.indices { key.pairs[place].referencedColumn = named.pairs[place].referencedColumn }
            return key
        }
        func following(_ design: TableDesign, _ original: TableDesign?) -> TableDesign {
            let known = original?.foreignKeys ?? []
            var design = design
            design.foreignKeys = design.foreignKeys.map { known.contains($0) ? $0 : followed($0, in: design) }
            return design
        }
        let originals = Dictionary(drafts.map { ($0.id, $0.original) }, uniquingKeysWith: { first, _ in first })
        for draft in drafts {
            let design = following(draft.design, draft.createsTable ? nil : draft.original)
            if design != draft.design { draft.design = design }
        }
        eachSnapshot { snapshot in
            for (id, design) in snapshot.designs {
                let isNew = snapshot.new.contains(id)
                snapshot.designs[id] = following(design, isNew ? nil : originals[id])
            }
        }
    }

    /// Goes on from `current`, a later reading of the same table, with every
    /// edit that still makes sense on it. The steps go on from it too.
    func rebase(_ draft: TableDesignDraft, onto current: TableDesign) {
        let before = draft.original
        let result = draft.design.rebased(from: before, onto: current, driver: driver)
        // The steps with the ids of this reading, or its columns would be
        // others in each of them.
        goOn(draft, from: result.original, with: result.design, isWorkedOut: false)
    }

    /// Goes on from `now`, what the statements that ran made of the table. Its
    /// elements have the ids of the draft, so nothing is matched by name: a
    /// column that took the name of a removed one is not that one.
    func advance(_ draft: TableDesignDraft, to now: TableDesign) {
        var now = now
        now.catalog = draft.original.catalog
        // By the names that everything gets, which the edits that are left
        // still lead to.
        let wanted = SchemaDesign(tables: [draft.design]).settled(from: SchemaDesign(tables: [draft.original]), driver: driver)
        let design = wanted.tables.first ?? draft.design
        let left = DesignEditDiff.edits(original: SchemaDesign(tables: [now]), edited: SchemaDesign(tables: [design]), driver: driver)
        goOn(draft, from: now, with: left.isEmpty ? now : design, isWorkedOut: true)
    }

    private func goOn(_ draft: TableDesignDraft, from original: TableDesign, with design: TableDesign, isWorkedOut: Bool) {
        let before = draft.original
        draft.rebase(original: original, design: design, isWorkedOut: isWorkedOut)
        acknowledged.remove(draft.id)
        // What ran is not undone by going back to an earlier step.
        eachSnapshot { snapshot in
            guard let design = snapshot.designs[draft.id] else { return }
            let carried = design.carried(from: before, onto: original, driver: driver)
            snapshot.designs[draft.id] = carried == original ? nil : carried
        }
        dropEmptySteps()
        pruneTicks()
    }

    /// Nobody can tell what ran for this table, so nothing is planned for it
    /// any more, in no step either. An open designer goes on without edits.
    func giveUp(_ draft: TableDesignDraft, from current: TableDesign? = nil) {
        forget([draft.id])
        draft.restart(from: current ?? draft.original)
        drafts.append(draft)
        settled = snapshot
    }

    /// Takes the table as it is on the server now and gives up its edits.
    func restart(_ draft: TableDesignDraft, from current: TableDesign) {
        let isHeld = draft.isHeldByDiagram
        rebase(draft, onto: current)
        change { edited, _ in
            edited.dropped.remove(draft.id)
            guard let place = edited.tables.firstIndex(where: { $0.id == draft.id }) else { return }
            edited.tables[place] = draft.original
        }
        draft.isHeldByDiagram = isHeld
    }

    /// The table that a draft was to make is there by now. What the draft has
    /// beyond it is an edit of that table from here on.
    @discardableResult
    func adopt(_ current: TableDesign, for draft: TableDesignDraft) -> TableDesignDraft {
        var empty = TableDesign(name: current.name, database: current.database, catalog: current.catalog)
        empty.id = draft.id
        let result = draft.design.rebased(from: empty, onto: current, driver: driver)
        return replace(draft, by: result.original, with: result.design, isWorkedOut: false)
    }

    /// As `adopt`, for a table that the statements of the app made. `now` has
    /// the ids of the draft.
    @discardableResult
    func adoptMade(_ now: TableDesign, for draft: TableDesignDraft) -> TableDesignDraft {
        var now = now
        now.catalog = draft.design.catalog
        let design = draft.planned
        let left = DesignEditDiff.edits(original: SchemaDesign(tables: [now]), edited: SchemaDesign(tables: [design]), driver: driver)
        return replace(draft, by: now, with: left.isEmpty ? now : design, isWorkedOut: true)
    }

    private func replace(
        _ draft: TableDesignDraft, by original: TableDesign, with design: TableDesign, isWorkedOut: Bool
    ) -> TableDesignDraft {
        let existing = TableDesignDraft(original)
        existing.rebase(original: original, design: design, isWorkedOut: isWorkedOut)
        existing.isHeldByDiagram = draft.isHeldByDiagram
        forget([draft.id])
        drafts.append(existing)
        settled = snapshot
        return existing
    }
}

/// What the list of planned changes shows of one table.
struct PlannedTable: Identifiable {
    let id: UUID
    let name: String
    let draft: TableDesignDraft
    let isRemoved: Bool
    let edits: [DesignEdit]
    let blocked: [BlockedEdit]
    let errors: [TableDesign.ValidationError]
    /// The columns that have to be ticked. Of a new or a removed table none.
    let review: AlterationReview
}

/// A planned table that is not on the server as it was when it was read.
struct SchemaConflict: Identifiable, Equatable {
    enum Kind: Equatable {
        /// What is different now. Empty for something a design does not show.
        case changed([DesignEdit])
        /// The table is gone, or has another name.
        case missing
        /// A new table is planned, and there is one of its name by now.
        case exists
        /// These tables refer to a table that is to be removed, and did not
        /// when that was planned.
        case referredTo(by: [String])
    }

    /// Of the draft.
    let id: UUID
    let name: String
    let kind: Kind
    /// The table as it was read just now. Nil for one that is gone.
    let current: TableDesign?
}

/// Orders the steps of the two lists that undo takes back in turn: what is
/// planned for the tables, and where they are on the diagram.
@MainActor
enum DiagramSteps {
    private static var last = 0

    static func next() -> Int {
        last += 1
        return last
    }
}
