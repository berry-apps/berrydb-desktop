import AppKit
import BerryDiagram
import BerryDriverKit
import BerryGraph
import BerryStore

/// What a person chose about the relationships that no key declares.
struct DiagramLikelyChoice: Sendable, Equatable {
    var isShown = false
    /// The wrong ones, by id. They stay hidden on this diagram.
    var hidden: Set<String> = []
}

struct DiagramLikelyCheck: Sendable, Equatable {
    /// False when the queries of the connection are not logged.
    let usesHistory: Bool
    let hiddenCount: Int
}

/// Which statements of the history have each join. Not for the main thread.
typealias DiagramJoinReader = @Sendable () -> [Set<DiagramJoin>: [Int]]

/// What people decided about the relationships of a database, and what is
/// known of its tables.
struct DiagramDecisions: Sendable {
    let decisions: RelationshipDecisions
    /// Nil where the window lists the tables of another database.
    let schema: SchemaSnapshot?
    let engine: SchemaSnapshot.Engine

    /// What of it counts, and the lines of what is confirmed and starts at a
    /// table of `model`. A line whose other table is not there has an end that
    /// says so, as that of a key.
    func confirmed(on model: DiagramModel) -> (decided: DecidedRelationships, lines: [DiagramRelationship]) {
        // One of a listed schema that the list does not have is gone.
        let others = model.tables.filter { !isListed($0.ref) }.map { table in
            SchemaSnapshot.Object(
                key: SchemaObjectKey(database: table.ref.database, name: table.ref.name, kind: SchemaObjectKind.table.rawValue),
                definition: nil, rules: nil
            )
        }
        var whole = SchemaSnapshot(
            engine: schema?.engine ?? engine, version: schema?.version ?? "", readAt: schema?.readAt ?? Date(), schemas: schema?.schemas ?? [],
            objects: (schema?.objects ?? []) + others, facts: schema?.facts
        )
        whole.limitedTo = schema == nil ? [] : schema?.limitedTo
        let here = Set(model.tables.map(\.id))
        let lines = decisions.isEmpty ? [] : decisions.relationships(in: whole).filter { line in
            here.contains(line.child) && !model.relationships.contains { decisions.declares($0.constraint, line.constraint) }
        }
        return (DecidedRelationships(decisions, in: whole), lines)
    }

    /// Whether the window lists the tables of its schema.
    private func isListed(_ table: TableRef) -> Bool {
        guard let schema else { return false }
        guard let listed = schema.limitedTo, let database = table.database else { return true }
        return listed.contains(database)
    }
}

/// What a diagram needs to show what people decided, and to decide.
@MainActor
struct DiagramRelationships {
    let editor: FindingAnswerEditor
    let rows: RelationshipRowsModel
    /// Moves when somebody can have decided something else.
    let revision: @MainActor () -> Int
    /// Nil where no decision can be kept. Without a decision the tables are
    /// read only when they are asked for.
    let read: @MainActor (_ withTables: Bool) async throws -> DiagramDecisions?
    /// What can be asked about the rows, by what is known of the tables.
    let readRows: @MainActor (RelationshipPlace, SchemaSnapshot) async -> RelationshipRows?
}

extension DiagramReading {
    /// With what people confirmed, and with the relationships that are likely
    /// where they are asked for.
    /// - Parameters:
    ///   - joins: nil without a history.
    ///   - people: nil where nothing can be decided.
    ///   - views: the views that have each join.
    /// - Throws: `CancellationError`.
    func checkingLikely(
        _ joins: [Set<DiagramJoin>: [Int]]?, _ people: DiagramDecisions? = nil, views: [Set<DiagramJoin>: [String]] = [:]
    ) throws -> DiagramReading {
        var reading = self
        (reading.model.guesses, reading.likely, reading.decided, reading.lacksDecisions) = ([], nil, nil, false)
        guard groups.isEmpty, !model.tables.isEmpty else { return reading }
        if let (decided, lines) = people?.confirmed(on: model) { (reading.decided, reading.model.guesses) = (decided, lines) }
        guard choice.likely.isShown else { return reading }
        // Not for a column whose target somebody confirmed.
        let found = try LikelyRelationships.find(in: reading.model, joins: joins ?? [:], views: views).filter { guess in
            guard let decisions = people?.decisions, let subject = RelationshipSubject(guess.constraint) else { return true }
            return !decisions.isRejected(subject.target, for: subject.columns, in: guess.constraint.source)
        }
        let shown = found.filter { !choice.likely.hidden.contains($0.id) }
        // In one order, so that the lines stay where they are when one of them
        // is confirmed.
        reading.model.guesses = (reading.model.guesses + shown).sorted { $0.id < $1.id }
        reading.likely = DiagramLikelyCheck(usesHistory: joins != nil, hiddenCount: found.count - shown.count)
        return reading
    }
}

extension DiagramTabState {
    var showsLikely: Bool { reading?.choice.likely.isShown == true }

    func toggleLikely() {
        joins = nil
        changeLikely { $0.isShown.toggle() }
    }

    func hideLikely(_ ids: [String]) {
        if case .keys(let selected)? = selection, Set(selected).isSubset(of: ids) { leaving = selection }
        changeLikely { $0.hidden.formUnion(ids) }
    }

    func showHiddenLikely() { changeLikely { $0.hidden = [] } }

    private func changeLikely(_ change: (inout DiagramLikelyChoice) -> Void) {
        guard canChange, let earlier = drawing, var reading = newest else { return }
        remember()
        change(&reading.choice.likely)
        show(reading, after: earlier) { [self] drawing in
            viewport = viewport.map { drawing.viewport($0, after: earlier) }
            guard let likely = drawing.likely else { return }
            NSAccessibility.announce(DiagramText.likely(drawing.model.likelyCount, likely))
        }
    }

    /// Nil when the task is cancelled.
    func checked(_ reading: DiagramReading) async -> DiagramReading? {
        let isShown = reading.choice.likely.isShown
        var history: [Set<DiagramJoin>: [Int]]?
        // One reading for all changes that are made before it ends.
        if isShown, let read = joinReader() {
            let task = joins ?? Task.detached { read() }
            joins = task
            history = await task.value
        }
        var people: DiagramDecisions?, isUnread = false
        do {
            people = try await decisions(withTables: isShown)?.value
        } catch {
            // The next time asks again.
            (self.people, isUnread) = (nil, true)
        }
        var views: [Set<DiagramJoin>: [String]] = [:]
        if isShown, let schema = people?.schema {
            let task = viewJoins ?? Task.detached { schema.joinsOfViews }
            viewJoins = task
            views = await task.value
        }
        var checked = await Self.checked(reading, history, people, views)
        checked?.lacksDecisions = isUnread
        return checked
    }

    private nonisolated static func checked(
        _ reading: DiagramReading, _ joins: [Set<DiagramJoin>: [Int]]?, _ people: DiagramDecisions?, _ views: [Set<DiagramJoin>: [String]]
    ) async -> DiagramReading? {
        try? reading.checkingLikely(joins, people, views: views)
    }

    // MARK: What people decided

    /// Read once for each time that somebody can have decided something. The
    /// tables of another database have the names, and not the decisions.
    private func decisions(withTables: Bool) -> Task<DiagramDecisions?, any Error>? {
        guard let relationships, otherDatabase == nil else { return nil }
        let revision = relationships.revision()
        if let known = people, known.revision == revision, known.hasTables || !withTables { return known.task }
        let task = Task { try await relationships.read(withTables) }
        people = (revision, withTables, task)
        return task
    }

    /// What can be asked about the rows of a line. What is read for that is not
    /// kept in `people`, by which `decideAgain` knows what the lines show.
    func rows(of place: RelationshipPlace) async -> RelationshipRows? {
        guard let relationships, otherDatabase == nil else { return nil }
        var schema = (try? await people?.task.value)?.schema
        if schema == nil { schema = (try? await relationships.read(true))?.schema }
        guard let schema else { return nil }
        return await relationships.readRows(place, schema)
    }

    /// Shows what was decided meanwhile, here or in another window. A diagram
    /// that shows the same lines after that stays as it is.
    func decideAgain() {
        guard let relationships, people?.revision != relationships.revision(), canLayOut else { return }
        // What is laid out just now can have asked before.
        guard unshown == nil, let before = reading else { return layOutAgain() }
        deciding?.cancel()
        deciding = Task {
            guard let now = await checked(before), !Task.isCancelled, unshown == nil, let reading, canLayOut else { return }
            guard reading.choice == before.choice, reading.model.tables == before.model.tables else { return layOutAgain() }
            if now.model.guesses == reading.model.guesses, now.likely == reading.likely, now.lacksDecisions == reading.lacksDecisions {
                decided(now.decided)
            } else {
                follow()
            }
        }
    }

    /// The one line that is selected and that no foreign key declares, as it
    /// is in the database and not as it is planned.
    var selectedRelationship: DiagramRelationship? {
        guard case .keys(let ids)? = selection, ids.count == 1 else { return nil }
        return reading?.model.guesses.first { $0.id == ids[0] }
    }

    /// The line whose panel is shown. One with a check of its rows keeps the
    /// panel while they are read, whatever is selected: a click beside the line
    /// is no wish to end that, and it has to stay in sight.
    var lineInPanel: DiagramRelationship? { checkedLine ?? selectedRelationship }

    private var checkedLine: DiagramRelationship? {
        guard let place = relationships?.rows.open?.place else { return nil }
        return reading?.model.guesses.first { line in RelationshipSubject(line.constraint).map(RelationshipPlace.columns) == place }
    }

    /// A check that does not read goes with the selection of its line, and any
    /// check with the line itself.
    func endHiddenCheck() {
        guard let rows = relationships?.rows, let open = rows.open else { return }
        if let line = checkedLine, open.reading.isRunning || line.id == selectedRelationship?.id { return }
        rows.close()
    }

    /// How many such lines are selected that run as one, about which nothing
    /// can be decided at once.
    var selectedTogether: Int {
        guard case .keys(let ids)? = selection, ids.count > 1 else { return 0 }
        return reading?.model.guesses.count { ids.contains($0.id) } ?? 0
    }

    func decide(_ decision: RelationshipDecisions.Decision, on subject: RelationshipSubject) {
        relationships?.editor.decide(RelationshipChoice(decision, subject, in: reading?.decided?.decisions))
    }

    /// Whether a person has to see first what a confirmation takes the place
    /// of. The panel of the line says it.
    func replacesAnother(_ line: DiagramRelationship) -> Bool {
        RelationshipSubject(line.constraint).flatMap { reading?.decided?.decisions.replaced(by: $0) } != nil
    }

    /// Hears of every decision that is made here, from whatever button.
    func willDecide(_ choice: RelationshipChoice) {
        decisionStamp = DiagramSteps.next()
        let selected = selectedRelationship.flatMap { RelationshipSubject($0.constraint) }
        leaving = choice.decision != .confirm && selected == choice.subject ? selection : nil
    }

    /// When the last decision was made that its notice can still undo.
    var decisionToUndo: Int? {
        guard let editor = relationships?.editor, editor.done != nil, editor.canUndo else { return nil }
        return decisionStamp
    }

    /// Whoever goes through the lines by keyboard goes on from the next one, or
    /// from its table after the last. Nil unless a person took the selected
    /// lines off just now: what another window does moves nothing here.
    func target(after leaving: DiagramTarget?, on now: DiagramModel) -> DiagramTarget? {
        guard let leaving, leaving == selection, case .keys(let ids) = leaving, let last = ids.max(),
              let line = reading?.model.guesses.first(where: { $0.id == last }), !now.lines.contains(where: { ids.contains($0.id) })
        else { return nil }
        let next = now.guesses.first { $0.id > last } ?? now.guesses.last
        return next.map { .keys([$0.id]) } ?? .table(line.child)
    }
}

extension DiagramText {
    /// How many statements of the history are read, the newest first.
    static let checkedQueries = 2000

    /// Which tables each line touches that no foreign key declares.
    static func undeclared(in model: DiagramModel) -> [DiagramNodeID: [DiagramRelationship]] {
        var lines: [DiagramNodeID: [DiagramRelationship]] = [:]
        for guess in model.guesses {
            for table in Set([guess.child, guess.parent]) { lines[table, default: []].append(guess) }
        }
        return lines
    }

    static func likelyRelationships(_ count: Int, _ bundle: Bundle) -> String {
        count == 1 ? localized("1 likely relationship", bundle) : localized("\(count) likely relationships", bundle)
    }

    static func confirmedRelationships(_ count: Int, _ bundle: Bundle) -> String {
        count == 1 ? localized("1 confirmed relationship", bundle) : localized("\(count) confirmed relationships", bundle)
    }

    /// Beside a line. Nil for a foreign key.
    static func standing(of line: DiagramRelationship, _ bundle: Bundle = berryModuleBundle) -> String? {
        guard line.isLikely else { return nil }
        return line.isConfirmed ? localized("confirmed", bundle) : localized("likely", bundle)
    }

    /// What the dashed lines of a picture are.
    static func dashedLines(in model: DiagramModel, _ bundle: Bundle = berryModuleBundle) -> [String] {
        [
            model.likelyCount > 0 ? localized("Dashed lines: likely relationships that no foreign key declares", bundle) : nil,
            model.confirmedCount > 0
                ? localized("Dashed lines with a check mark: relationships that a person confirmed and no foreign key declares", bundle) : nil,
        ].compactMap(\.self)
    }

    /// What was found and what it was found by, also when it is nothing.
    static func likely(_ count: Int, _ check: DiagramLikelyCheck, _ bundle: Bundle = berryModuleBundle) -> String {
        let hidden: String? = switch check.hiddenCount {
        case 0: nil
        case 1: localized("1 is hidden.", bundle)
        default: localized("\(check.hiddenCount) are hidden.", bundle)
        }
        let basis = check.usesHistory
            ? localized("Names, types and the joins in the query history were checked.", bundle)
            : localized("Names and types were checked. Joins were not, because queries of this connection are not logged.", bundle)
        let found: String? = if count > 0 {
            likelyRelationships(count, bundle) + ". " + localized("No foreign key declares them.", bundle)
        } else {
            hidden == nil ? localized("No likely relationships were found.", bundle) : nil
        }
        return [found, hidden, basis].compactMap { $0 }.joined(separator: " ")
    }

    /// Without a full stop, for a list of them.
    static func reasons(_ evidence: DiagramEvidence, for key: DiagramRelationship, in model: DiagramModel, _ bundle: Bundle) -> [String] {
        let parent = name(of: key.constraint.target, in: model)
        let referenced = Set(key.constraint.pairs.compactMap(\.referencedColumn))
        let primary = model.tables.first { $0.id == key.parent }?.columns.filter(\.isPrimaryKey).map(\.name)
        let isPrimary = primary.map { Set($0) } == referenced
        let name = switch (isPrimary, key.constraint.pairs.count > 1) {
        case (true, false): localized("Name and type match the primary key of \(parent)", bundle)
        case (false, false): localized("Name and type match a unique key of \(parent)", bundle)
        case (true, true): localized("Names and types match the primary key of \(parent)", bundle)
        case (false, true): localized("Names and types match a unique key of \(parent)", bundle)
        }
        return [evidence.matchesName ? name : nil, joined(evidence.views.count, evidence.queryCount, bundle)].compactMap { $0 }
    }

    /// How many views and statements of the history join the columns.
    private static func joined(_ views: Int, _ queries: Int, _ bundle: Bundle) -> String? {
        switch (views, queries) {
        case (0, 0): nil
        case (0, 1): localized("Joined in 1 query in history", bundle)
        case (0, _): localized("Joined in \(queries) queries in history", bundle)
        case (1, 0): localized("Joined in 1 view", bundle)
        case (_, 0): localized("Joined in \(views) views", bundle)
        case (1, 1): localized("Joined in 1 view and 1 query in history", bundle)
        case (1, _): localized("Joined in 1 view and \(queries) queries in history", bundle)
        case (_, 1): localized("Joined in \(views) views and 1 query in history", bundle)
        case (_, _): localized("Joined in \(views) views and \(queries) queries in history", bundle)
        }
    }
}

extension DiagramModel {
    var confirmedCount: Int { guesses.count(where: \.isConfirmed) }
    var likelyCount: Int { guesses.count - confirmedCount }
}
