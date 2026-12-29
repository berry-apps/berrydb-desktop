import AppKit
import BerryDiagram
import BerryDriverKit
import BerryGraph
import Observation

/// Tables that a person asks for, and the one on the diagram they are next to.
/// Or all that were taken off.
enum DiagramAddition: Equatable {
    case tables([TableRef], nextTo: DiagramNodeID?)
    case children(of: DiagramNodeID)
    case takenOff
    /// The tables of a path that are not on the diagram, which had `choice`
    /// before a path was shown.
    case path([TableRef], keys: [String], choice: DiagramChoice)

    var table: DiagramNodeID? {
        switch self {
        case .tables(_, let table): table
        case .children(let table): table
        case .takenOff, .path: nil
        }
    }
}

/// The tab of a diagram of a table or a schema. It holds what was
/// read for as long as the tab is open. Only what a person arranged on a kept
/// diagram is written to disk.
@MainActor
@Observable
public final class DiagramTabState {
    /// How long before the tab offers to stop.
    static let longPatience = Duration.seconds(1)
    static let messageDuration = Duration.seconds(2)
    /// An error is longer to read and is not expected.
    static let errorDuration = Duration.seconds(6)

    let loader: DiagramLoader
    let exporter: DiagramExporter
    let driver: DriverID

    /// What the canvas shows: the finished diagram, or after a moment the one
    /// table that is known from the start.
    private(set) var drawing: DiagramDrawing?
    /// What `drawing` was made from. Nil until a reading ended.
    private(set) var reading: DiagramReading?
    /// What is planned for the tables and not applied. It is drawn over
    /// `reading`, which stays what the server has.
    @ObservationIgnored private(set) var plan: DiagramPlan?
    /// The plan that `drawing` shows.
    @ObservationIgnored private var drawnPlan: DiagramPlan?
    /// The new tables that were planned on this diagram. No key need join
    /// them to its other tables.
    @ObservationIgnored var madeTables: Set<UUID> = []
    /// The ID of the tab in a window of its own, which finds it by that
    /// whatever its table is called later.
    @ObservationIgnored var windowID: String?
    private(set) var showsProgress = false
    /// Says why the diagram could not be read again, or no tables added. The
    /// one from before stays.
    private(set) var reloadFailure: String?
    /// The outcome of the last copy or reload, for a moment.
    private(set) var message: String?

    /// What a person scrolled or zoomed to. Nil before that. Of a kept
    /// diagram it is written with the next change, or when the tab is closed.
    @ObservationIgnored var viewport: DiagramViewport?
    var selection: DiagramTarget? {
        didSet {
            guard selection != oldValue else { return }
            finder.follow(selection)
            endHiddenCheck()
        }
    }
    let finder = DiagramFinder()
    /// The chain of keys that is shown between two tables.
    var path: DiagramShownPath?
    /// Names in the statement that the diagram was opened from that are none
    /// of the listed tables.
    private(set) var unknownNames: [String] = []
    /// Set to select it on a canvas that is on the screen already.
    var wanted: DiagramTarget?
    /// What a person arranged, and the database that was read. The connection
    /// can move to another one while the tab is open.
    private(set) var document: DiagramDocument
    /// The database that the connection of a kept diagram is in. Nil when it
    /// makes no difference.
    private(set) var connected: String?
    /// The tables in the schemas of the diagram that were new when it was last
    /// compared with them.
    var unseen: [TableRef] = []
    /// All that are open, in every window.
    static let openTabs = NSHashTable<DiagramTabState>.weakObjects()
    /// Whether to say that only a kept diagram can be changed. Nil until a
    /// person has tried, and said once.
    var keepingHint: Bool?
    /// Set to give the keyboard to a canvas that is on the screen already.
    var wantsFocus = false
    /// What a change of the tables is asked for in.
    var schemaForm: SchemaForm?
    /// The statements of all that is planned, before they run.
    var schemaReview: ReviewChangesSheetModel?

    /// How long the canvas stays empty before it shows that something is
    /// being read. Most diagrams are there sooner, and a card that comes and
    /// goes before them would only flicker.
    private let patience: Duration
    let pasteboard: NSPasteboard
    /// Nil where no queries are logged.
    let joinReader: @MainActor () -> DiagramJoinReader?
    /// What it read, for as long as the diagram is not read again.
    @ObservationIgnored var joins: Task<[Set<DiagramJoin>: [Int]], Never>?
    /// Nil where nothing can be decided about a relationship.
    let relationships: DiagramRelationships?
    /// What people decided, when it was read, and whether with what is known of
    /// the tables.
    @ObservationIgnored var people: (revision: Int, hasTables: Bool, task: Task<DiagramDecisions?, any Error>)?
    /// Which views have each join, for as long as `joins`.
    @ObservationIgnored var viewJoins: Task<[Set<DiagramJoin>: [String]], Never>?
    @ObservationIgnored var deciding: Task<Void, Never>?
    /// Where the last decision stands among the steps that can be undone.
    @ObservationIgnored var decisionStamp: Int?
    /// The selected lines, once a person took them off.
    @ObservationIgnored var leaving: DiagramTarget?
    private let picture: @Sendable (DiagramDrawing) -> Picture
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var arranging: Task<Void, Never>?
    /// What is not on the screen yet, and what to do once it is.
    @ObservationIgnored private(set) var unshown: (reading: DiagramReading, finish: (DiagramDrawing) -> Void)?
    /// What the last reading was for. Nil when it was for all of the diagram.
    @ObservationIgnored private var addition: DiagramAddition?
    /// The change and the tables that the last reading started from.
    @ObservationIgnored private var start: (version: Int, tables: Set<DiagramNodeID>) = (0, [])
    /// The database that is being read in place of the one the diagram is of.
    /// The diagram moves to it once everything was read, so that a reading that
    /// fails changes nothing in the other windows.
    @ObservationIgnored private var next: String?
    @ObservationIgnored private var copying: Task<Void, Never>?
    @ObservationIgnored var searching: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    @ObservationIgnored private var announcing: Task<Void, Never>?

    init(
        loader: DiagramLoader, database: String, driver: DriverID, patience: Duration = .milliseconds(300),
        pasteboard: NSPasteboard = .general, exporter: DiagramExporter = DiagramExporter(),
        relationships: DiagramRelationships? = nil, joinReader: @escaping @MainActor () -> DiagramJoinReader? = { nil },
        picture: @escaping @Sendable (DiagramDrawing) -> Picture = { DiagramTabState.picture(of: $0) }
    ) {
        self.loader = loader
        document = DiagramDocument(database: database)
        self.driver = driver
        self.patience = patience
        self.pasteboard = pasteboard
        self.exporter = exporter
        self.relationships = relationships
        self.joinReader = joinReader
        self.picture = picture
        loader.onEnd = { [weak self] in self?.arrange($0) }
        relationships?.editor.onDecide = { [weak self] in self?.willDecide($0) }
    }

    var subject: DiagramSubject { loader.subject }
    var isReading: Bool { loader.progress != nil }
    var isComplete: Bool { reading != nil && reading?.interruption == nil && otherDatabase == nil }
    /// Whether tables can be added and taken off. Not before the last change
    /// is on the screen, or one of the two would be lost.
    var canChange: Bool { isComplete && !isReading && unshown == nil && !hasGroups }
    /// Whether the cards are groups of tables.
    var hasGroups: Bool { reading?.groups.isEmpty == false }

    /// The table of a card, when its columns were read. A card without them
    /// stands for a table that is not there or that the account cannot read.
    /// Also a table to choose from.
    func readTable(_ id: DiagramNodeID) -> SchemaObject? {
        guard let ref = reading?.model.tables.first(where: { $0.id == id && $0.state == .loaded })?.ref
            ?? reading?.tablesToChoose.first(where: { DiagramNodeID($0) == id }) else { return nil }
        return SchemaObject(kind: .table, name: ref.name, database: ref.database, catalog: subject.catalog)
    }

    /// What the card of a group opens. Nil for the card of a table.
    func group(_ id: DiagramNodeID) -> DiagramSubject? {
        guard case .schema(let schema, _, let catalog) = subject, let group = reading?.groups[id] else { return nil }
        return .group(group.tables, name: DiagramText.name(of: group), schema: schema, catalog: catalog)
    }

    // MARK: Reading

    /// Before the first reading.
    /// - Parameter connected: the database that the connection is in, where
    ///   the names of the tables do not say it.
    func open(_ document: DiagramDocument, connectedTo connected: String? = nil) {
        (self.document, self.connected) = (document, connected)
        Self.openTabs.add(self)
    }

    /// Reads the tables of these names from the database that the connection
    /// is in, and keeps the diagram as one of that database from then on.
    func readFromOtherDatabase() {
        guard let otherDatabase, !isReading else { return }
        next = otherDatabase
        load()
    }

    /// Reads the tables, or reads them again. A diagram that is complete stays
    /// on the screen until the next one is.
    func load() { read(nil) }

    /// Reads other tables in place of these, with the changes a person made.
    func load(_ subject: DiagramSubject) {
        loader.change(to: subject)
        load()
    }

    /// Reads the tables of a statement in place of those of another one.
    func load(_ subject: DiagramSubject, without names: [String]) {
        unknownNames = names
        path = nil
        reading?.choice = DiagramChoice()
        load(subject)
    }

    /// Reads the diagram with more tables. What a person added is read again
    /// with the rest from then on.
    func add(_ addition: DiagramAddition) {
        if canChange { read(addition) }
    }

    /// Does again what failed or was stopped.
    func tryAgain() { read(reloadFailure == nil ? nil : addition) }

    private func read(_ addition: DiagramAddition?) {
        guard !isReading else { return }
        if next == nil, let other = otherDatabase, case .saved(_, let tables, _, _) = subject {
            var reading = DiagramReading(root: nil, model: DiagramModelBuilder.model(
                of: document.choice.tables(after: tables), details: [], keys: [], unread: .failed(DiagramText.columnsNotRead())
            ))
            reading.interruption = .failed(DiagramText.otherDatabase(database, now: other))
            return arrange(reading)
        }
        self.addition = addition
        start = (document.version, Set((newest?.model.tables ?? []).map(\.id)))
        if addition == nil { (joins, viewJoins, people) = (nil, nil, nil) }
        message = nil
        // With a change that is still being laid out.
        var choice = isKept ? document.choice : newest?.choice ?? DiagramChoice()
        if case .tables(let tables, _)? = addition { choice.add(tables) }
        if addition == .takenOff { choice.putBack() }
        if case .path(let tables, _, let earlier)? = addition {
            let likely = choice.likely
            choice = earlier
            choice.likely = likely
            choice.add(tables)
        }
        let parent: DiagramNodeID? = if case .children(let id)? = addition { id } else { nil }
        let isOpen = isComplete && reading?.tablesToChoose.isEmpty == true
        loader.start(
            choice, addingChildrenOf: parent.flatMap(ref), limit: isOpen ? DiagramLoader.openSchemaLimit : DiagramLoader.schemaLimit
        )
        waiting?.cancel()
        waiting = Task {
            await showProgress()
        }
    }

    private func ref(of table: DiagramNodeID) -> TableRef? { reading?.model.tables.first { $0.id == table }?.ref }

    private func showProgress() async {
        try? await Task.sleep(nanoseconds: patience.nanoseconds)
        guard !Task.isCancelled else { return }
        if drawing == nil {
            let known = loader.placeholder
            // Of a schema nothing is known yet.
            if known.root != nil {
                let card = await Self.drawing(of: known, expanded: [])
                guard !Task.isCancelled, drawing == nil else { return }
                drawing = card
            }
        }
        try? await Task.sleep(nanoseconds: max(Self.longPatience - patience, .zero).nanoseconds)
        guard !Task.isCancelled else { return }
        showsProgress = true
    }

    /// Lays out what was read and shows it in one step: cards that appear one
    /// after the other would have to move for each other.
    private func arrange(_ read: DiagramReading) {
        let moved = next
        next = nil
        if let interruption = read.interruption, isComplete || moved != nil {
            endProgress()
            // Whoever stopped it knows, and nothing on the screen changed.
            if case .failed(let reason) = interruption {
                reloadFailure = addition == nil ? DiagramText.notReloaded(reason) : DiagramText.notAdded(reason)
            }
            if canLayOut, isKept && document.version != start.version || plan != drawnPlan {
                layOutAgain()
            } else {
                // Decisions wait for the end of a reading.
                decideAgain()
            }
            return
        }
        if let moved { (document.database, document.known) = (moved, [:]) }
        let reading = withChanges(read)
        // Nothing is on both of a diagram of tables and one of groups.
        let earlier = isComplete && hasGroups != reading.groups.isEmpty ? drawing : nil
        var focus: DiagramTarget?
        // The diagram often looks the same as before.
        var text = DiagramText.reloaded(at: reading.readAt)
        let new = addition == nil ? [] : read.model.tables.map(\.id).filter { !start.tables.contains($0) }
        if let addition {
            focus = (new.count == 1 ? new[0] : addition.table).map { .table($0) }
            text = addition.table.flatMap(ref).map { DiagramText.added(new.count, further: reading.furtherChildCount, to: $0.name, on: driver) }
                ?? (addition == .takenOff ? DiagramText.putBack(new.count) : DiagramText.added(new.count, further: 0, to: "", on: driver))
            if case .path = addition, let path { text = DiagramText.shown(path) }
        }
        if addition != nil { remember() }
        show(reading, after: earlier, anchor: addition?.table, focus: focus) { [self] drawing in
            endProgress()
            reloadFailure = nil
            if earlier == nil, let kept = document.written?.viewport {
                viewport = kept.moved(by: drawing.offset)
                return
            }
            // Unlike a focus, this waits for a tab that is not in front.
            if case .path(_, let keys, _)? = addition, drawing.contains(.keys(keys)) { wanted = .keys(keys) }
            // The cards stand elsewhere than on one that was not complete.
            viewport = earlier.flatMap { earlier in viewport.map { drawing.viewport($0, after: earlier) } }
            // Another change can have taken them off again.
            guard new.isEmpty || new.contains(where: { drawing.frame(of: $0) != nil }) else { return }
            if earlier != nil, !drawing.cards.isEmpty { announce(text, for: addition == nil ? Self.messageDuration : Self.errorDuration) }
        }
    }

    /// With what other windows changed since the reading began.
    private func withChanges(_ read: DiagramReading) -> DiagramReading {
        guard document.version != start.version, read.interruption == nil, let now = document.reading else { return read }
        var reading = now.updated(from: read)
        guard addition != nil else { return reading }
        let (tables, shown) = (Set(read.model.tables.map(\.id)), Set(reading.model.tables.map(\.id)))
        // A path takes the tables of the one before it off.
        for table in start.tables.subtracting(tables) where shown.contains(table) { reading.remove(table) }
        let new = read.model.tables.filter { !start.tables.contains($0.id) && !shown.contains($0.id) }
        let ids = Set(new.map(\.id))
        reading.model.tables += new
        reading.model.relationships += read.model.relationships.filter { ids.contains($0.child) }
        reading.model.tablesWithHiddenKeys.formUnion(read.model.tablesWithHiddenKeys.intersection(ids))
        reading.choice.add(new.map(\.ref))
        return reading
    }

    /// Takes a table off the diagram. The one it was opened from stays, and
    /// so does the last one.
    func remove(_ table: DiagramNodeID) {
        guard canChange, let earlier = drawing, var reading = newest, table != reading.root, let ref = ref(of: table) else { return }
        // Whoever goes through the tables by keyboard goes on from the next.
        let order = earlier.tablesInOrder
        guard order.count > 1 else { return }
        remember()
        document.board?.remove(table)
        reading.remove(table)
        let index = order.firstIndex(of: table) ?? 0
        let next = index + 1 < order.count ? order[index + 1] : order[max(index - 1, 0)]
        show(reading, after: earlier, anchor: next, focus: selection == .table(table) ? .table(next) : nil) { [self] drawing in
            viewport = viewport.map { drawing.viewport($0, after: earlier) }
            announce(DiagramText.removed(ref.name), for: Self.messageDuration)
        }
    }

    /// Opens the card of a table to all of its columns, or folds it.
    /// - Parameter column: one to go to on the open card.
    func toggleColumns(of table: DiagramNodeID, showing column: String? = nil) {
        remember()
        document.expanded.formSymmetricDifference([table])
        guard let reading = newest else { return }
        show(
            reading, after: unshown == nil || isComplete ? drawing : nil, anchor: table, focus: column.map { _ in .table(table) }, column: column,
            finish: unshown?.finish ?? { _ in }
        )
    }

    /// - Parameter isOwn: false for a change that another window made and laid
    ///   out. Where the cards are is kept from the window that made it alone,
    ///   or two connections that know other columns would change it in turn.
    func show(
        _ reading: DiagramReading, after earlier: DiagramDrawing?, anchor: DiagramNodeID? = nil, focus: DiagramTarget? = nil,
        column: String? = nil, isOwn: Bool = true, finish: @escaping (DiagramDrawing) -> Void = { _ in }
    ) {
        arranging?.cancel()
        unshown = (reading, finish)
        if isOwn {
            document.version += 1
            if isKept, reading.interruption == nil, otherDatabase == nil { document.reading = reading }
        }
        let (version, expanded, board, arrangement) = (document.version, document.expanded, document.board, document.arrangement)
        let plan = plan
        arranging = Task {
            guard let reading = await checked(reading) else { return }
            let next = focus == nil ? target(after: leaving, on: reading.model) : nil
            guard var drawing = await Self.drawing(
                of: reading, showing: plan, expanded: expanded, on: board, arranging: arrangement, after: earlier, anchor: anchor,
                focus: focus ?? next
            ), !Task.isCancelled else { return }
            drawing.focusedColumn = column
            unshown = nil
            finish(drawing)
            leaving = nil
            // The panel that had the keyboard is gone with its line.
            if next != nil { wantsFocus = true }
            self.reading = reading
            endHiddenCheck()
            self.drawing = drawing
            drawnPlan = plan
            guard isOwn, isKept else { return }
            // Without its tables it has no lines to be kept.
            guard isComplete, let placed = drawing.board else { return document.handOver(from: self) }
            if version == document.version { document.settle(placed, by: self) }
        }
    }

    /// The lines are the same, so the diagram is not laid out again.
    func decided(_ decided: DecidedRelationships?) { reading?.decided = decided }

    private func endProgress() {
        waiting?.cancel()
        showsProgress = false
    }

    /// Draws what is planned. A reading that is under way does it when it
    /// ends.
    func show(_ plan: DiagramPlan?) {
        guard plan != self.plan else { return }
        self.plan = plan
        if canLayOut { layOutAgain() }
    }

    /// Tables were renamed or made in the database. The next reading looks
    /// for them by the names they have now, and their cards stay where the
    /// planned ones were.
    func follow(_ tables: [DiagramNodeID: TableRef], as subject: DiagramSubject) {
        // Where the cards of before are laid out just now is not kept.
        document.version += 1
        document.follow(tables, as: subject)
        if !isKept { reading?.choice.follow(tables) }
        madeTables = madeTables.filter { tables[DiagramPlan.node(ofNew: $0)] == nil }
        if case .table(let id) = selection, let ref = tables[id] { selection = .table(DiagramNodeID(ref)) }
        if subject != self.subject { loader.change(to: subject) }
    }

    /// Off the main actor. Nil when the task is cancelled.
    private nonisolated static func drawing(
        of reading: DiagramReading, showing plan: DiagramPlan? = nil, expanded: Set<DiagramNodeID>, on board: DiagramBoard? = nil,
        arranging arrangement: DiagramArrangement? = nil, after earlier: DiagramDrawing? = nil, anchor: DiagramNodeID? = nil,
        focus: DiagramTarget? = nil
    ) async -> DiagramDrawing? {
        try? DiagramDrawing(
            reading.showing(plan), expanded: expanded, on: board, arranging: arrangement, after: earlier, anchor: anchor, focus: focus
        )
    }

    /// Stops all work of a tab that is closed.
    func cancel() {
        write()
        Self.openTabs.remove(self)
        if unshown != nil { document.handOver(from: self) }
        joins?.cancel()
        viewJoins?.cancel()
        deciding?.cancel()
        relationships?.rows.close()
        loader.cancel()
        waiting?.cancel()
        arranging?.cancel()
        copying?.cancel()
        searching?.cancel()
        finder.cancel()
        saving?.cancel()
        announcing?.cancel()
        unshown = nil
        showsProgress = false
    }

    // MARK: Messages

    func announce(_ text: String, for duration: Duration) {
        message = text
        NSAccessibility.announce(text)
        announcing?.cancel()
        announcing = Task {
            try? await Task.sleep(nanoseconds: duration.nanoseconds)
            guard !Task.isCancelled else { return }
            message = nil
        }
    }

    // MARK: Copying

    /// In pixels and in shapes; an app that is pasted into takes the one it
    /// prefers. A very large diagram has no pixels.
    typealias Picture = (png: Data?, pdf: Data?)

    nonisolated static func picture(of drawing: DiagramDrawing) -> Picture {
        drawing.picture.copy()
    }

    /// False for the card that stands in while the tables are read.
    var canCopy: Bool { reading != nil && drawing?.cards.isEmpty == false }
    /// The text formats have no word for a group.
    var copyFormats: [DiagramCopyFormat] { hasGroups ? [.picture] : DiagramCopyFormat.allCases }

    /// Puts all of the diagram on the pasteboard.
    func copy(as format: DiagramCopyFormat) {
        guard canCopy, let drawing, let reading else { return }
        let hasPlan = drawnPlan != nil
        copying?.cancel()
        message = nil
        copying = Task {
            if let written = await Self.text(of: reading, expanded: expanded.union([reading.root].compactMap { $0 }), as: format) {
                guard !Task.isCancelled else { return }
                GridCopy.write(written.text, formulaProtected: false, to: pasteboard)
                let missing = DiagramText.notIncluded(written.losses) + (hasPlan ? [DiagramText.planLeftOut()] : [])
                announce(
                    ([DiagramText.copied(tableCount: reading.model.tables.count, as: format)] + missing).joined(separator: " "),
                    for: missing.isEmpty ? Self.messageDuration : Self.errorDuration
                )
                return
            }
            let made = await Self.make(picture, of: drawing)
            guard !Task.isCancelled else { return }
            DiagramExporter.put(made, on: pasteboard)
            announce(
                DiagramText.copied(
                    tableCount: reading.model.tables.count, areGroups: !reading.groups.isEmpty, hasPNG: made.png != nil, hasPDF: made.pdf != nil
                ),
                for: made.png == nil ? Self.errorDuration : Self.messageDuration
            )
        }
    }

    /// Off the main actor: a large picture takes a while.
    private nonisolated static func make(
        _ picture: @Sendable (DiagramDrawing) -> Picture, of drawing: DiagramDrawing
    ) async -> Picture {
        picture(drawing)
    }

    /// Off the main actor. The text has the columns that the cards show, and
    /// every one of the table the diagram was opened from, whose card stops at
    /// 40. Nil for the picture.
    private nonisolated static func text(
        of reading: DiagramReading, expanded: Set<DiagramNodeID>, as format: DiagramCopyFormat
    ) async -> WrittenDiagram? {
        let (model, omitted) = (reading.model, reading.omittedTableCount)
        return switch format {
        case .picture: nil
        case .mermaid: MermaidWriter.text(of: model, detail: .keys, expanded: expanded, omittedTableCount: omitted)
        case .dbml: DBMLWriter.text(of: model, detail: .keys, expanded: expanded, omittedTableCount: omitted)
        }
    }

    // MARK: Saving and printing

    /// One at a time.
    var canExport: Bool { canCopy && saving == nil }

    /// Asks where to save the diagram, or the tables that belong to what is
    /// selected.
    func export() {
        guard canExport, let drawing, let reading else { return }
        let (expanded, selection, plan) = (expanded, selection, drawnPlan)
        saving = Task {
            defer { saving = nil }
            let contents = await Self.contents(of: drawing, reading, showing: plan, expanded: expanded, selection: selection, from: loader)
            guard !Task.isCancelled, let file = await exporter.save(contents, named: name) else { return }
            // A picture shows the plan, and a text is of what the server has.
            let isText = [DiagramFileFormat.mermaid, .dbml, .sql].map(\.fileExtension).contains((file as NSString).pathExtension.lowercased())
            let leftOut = plan != nil && isText ? [DiagramText.planLeftOut()] : []
            announce(([DiagramText.saved(file)] + leftOut).joined(separator: " "), for: leftOut.isEmpty ? Self.messageDuration : Self.errorDuration)
        }
    }

    /// Prints all of the diagram.
    func print() {
        guard canExport, let drawing else { return }
        let window = DiagramPrint.window
        saving = Task {
            defer { saving = nil }
            await exporter.print(drawing.picture, named: name, on: window)
        }
    }

    /// All of the diagram as a picture to be dragged to another app.
    func promise() -> DiagramFilePromise? {
        guard canCopy, let drawing else { return nil }
        return exporter.promise(of: DiagramFileContent(picture: drawing.picture), named: name)
    }

    /// Off the main actor: the tables that are selected are laid out again,
    /// or they would stand as far apart as they do between the others.
    private nonisolated static func contents(
        of drawing: DiagramDrawing, _ reading: DiagramReading, showing plan: DiagramPlan?, expanded: Set<DiagramNodeID>,
        selection: DiagramTarget?, from loader: DiagramLoader
    ) async -> [DiagramFileContent] {
        func content(_ reading: DiagramReading, _ drawing: DiagramDrawing, title: String) async -> DiagramFileContent {
            var content = await file(reading, drawing, title: title)
            guard reading.model.likelyCount > 0 else { return content }
            // What a person confirmed is on every picture of the diagram.
            var declared = reading
            declared.model.guesses.removeAll { !$0.isConfirmed }
            if let drawing = await Self.drawing(of: declared, showing: plan, expanded: expanded, on: drawing.board, after: drawing) {
                content.declared = [await file(declared, drawing, title: title)]
            }
            return content
        }
        func file(_ reading: DiagramReading, _ drawing: DiagramDrawing, title: String) async -> DiagramFileContent {
            var content = DiagramFileContent(title: title, picture: drawing.picture)
            content.hasUndeclared = !reading.model.guesses.isEmpty
            guard reading.groups.isEmpty else { return content }
            let expanded = expanded.union([reading.root].compactMap { $0 })
            content.texts[.mermaid] = await text(of: reading, expanded: expanded, as: .mermaid)
            content.statements = await loader.statements(making: reading.model.tables.map(\.ref))
            content.missingParents = reading.model.absentParents(of: reading.model.relationships)
            content.texts[.dbml] = await text(of: reading, expanded: expanded, as: .dbml)
            return content
        }
        let count = reading.model.tables.count
        let all = await content(reading, drawing, title: DiagramText.all(tableCount: count, areGroups: !reading.groups.isEmpty))
        guard let selection, reading.groups.isEmpty else { return [all] }
        let part = reading.only(drawing.scene.tables(of: selection))
        let tables = part.model.tables
        let first: DiagramNodeID? = switch selection {
        case .table(let id): id
        case .keys(let ids): part.model.lines.first { ids.contains($0.id) }?.child
        case .note, .area: nil
        }
        guard tables.count < count, let name = tables.first(where: { $0.id == first })?.ref.name,
              let picture = await Self.drawing(of: part, showing: plan?.showing([]), expanded: expanded) else { return [all] }
        return [all, await content(part, picture, title: DiagramText.selected(name, others: tables.count - 1))]
    }

    /// What VoiceOver reads for the canvas as a whole.
    var summary: String {
        let count = reading?.model.tables.count
        if let count, hasGroups { return DiagramText.summary(ofSchema: subject.name, groupCount: count) }
        guard case .table(let table) = subject else { return DiagramText.summary(ofSchema: name, tableCount: count) }
        return DiagramText.summary(of: table.name, neighbourCount: count.map { $0 - 1 + (reading?.omittedTableCount ?? 0) })
    }
}

/// What Copy offers, in the order of its menu.
enum DiagramCopyFormat: String, CaseIterable {
    case picture, mermaid = "Mermaid", dbml = "DBML"

    var title: String {
        switch self {
        case .picture: L("Copy as Picture")
        case .mermaid: L("Copy as Mermaid")
        case .dbml: L("Copy as DBML")
        }
    }
}
