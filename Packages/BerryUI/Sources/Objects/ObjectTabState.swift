import AppKit
import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation
import Observation

/// One thing read from the server: what the last successful read brought and
/// when, and why the last one failed.
struct ObjectReading<Value: Sendable>: Sendable {
    private(set) var value: Value?
    private(set) var readAt: Date?
    private(set) var failure: QueryFailure?
    private(set) var isReading = false

    mutating func begin() { isReading = true }

    mutating func stop() { isReading = false }

    /// Takes away what was read, which does not fit the rest of the page any
    /// more.
    mutating func clear() { (value, readAt, failure) = (nil, nil, nil) }

    /// A part of the answer came, and the reading goes on.
    mutating func add(_ value: Value, at date: Date) {
        finish(value, at: date)
        isReading = true
    }

    mutating func finish(_ value: Value, at date: Date) {
        self.value = value
        readAt = date
        failure = nil
        isReading = false
    }

    /// What was read before stays.
    mutating func fail(_ failure: QueryFailure) {
        self.failure = failure
        isReading = false
    }
}

/// The foreign keys of a table in both directions. A key of a table to itself
/// is in both.
struct ObjectKeys: Sendable, Equatable {
    let outgoing: [ForeignKeyConstraint]
    let incoming: [ForeignKeyConstraint]

    /// `touching` has only keys that `table` has or that refer to it.
    init(_ touching: [ForeignKeyConstraint], of table: TableRef) {
        let own = TableRef(database: table.database, name: table.name)
        outgoing = touching.filter { $0.source == own }
        incoming = touching.filter { $0.target == own || $0.source != own }
    }
}

/// The tab of one table, view, routine or trigger: what it is and its
/// definition.
@MainActor
@Observable
public final class ObjectTabState {
    enum Section: String, CaseIterable, Identifiable {
        case overview, definition

        var id: Self { self }
    }

    /// An open transaction of the person, and what it means for the tab. The
    /// tab reads on another connection, which does not see the changes of the
    /// transaction. It reads again by itself once the transaction has ended,
    /// and before that only when somebody asks for it.
    enum Waiting: Equatable {
        /// The schema was listed again, so the transaction may have changed
        /// the object.
        case changed
        /// The other connection could not read the object, which the
        /// transaction may have made, renamed or locked.
        case unseen
        /// There is no other connection.
        case noConnection
    }

    /// How far a count came whose answer was not waited for.
    struct PassedRows: Equatable {
        let count: Int64
        /// The count did end, and what is read after it did not.
        let isComplete: Bool
        let readAt: Date
    }

    /// Why the shown section is missing or out of date.
    enum Obstacle {
        case gone
        case waiting(Waiting)
        case failed(QueryFailure)
    }

    /// What a new list of the schema says about the object.
    enum Listing {
        case listed
        case gone
        /// The list is of another database, or never had the object.
        case unknown
    }

    let object: SchemaObject
    let driver: DriverID
    /// The database that holds the object, or the file.
    let database: String

    /// Reads the section when it is shown for the first time.
    var section: Section {
        didSet {
            guard section != oldValue else { return }
            said.clear()
            readIfNeeded()
        }
    }

    private(set) var detail = ObjectReading<TableDetail>()
    private(set) var keys = ObjectReading<ObjectKeys>()
    /// Where the columns of a view come from. They belong to the columns that
    /// are on the page.
    private(set) var sources = ObjectReading<ObjectSources>()
    /// Nothing is known about the sources on this engine.
    private var hasNoSources = false
    /// The columns were read again and the sources were not, since nobody
    /// asked for them on a production connection.
    private var leavesSourcesOut = false
    /// Opening the page asks for the sources once.
    @ObservationIgnored private var hasAskedForSources = false
    /// What `sourceNotes` said before the sources were asked for again.
    private var notesBefore: [ViewColumnText.Note] = []
    /// The comments of the columns, and the query of a view, with which the
    /// names of people are compared.
    private(set) var rules = ObjectReading<TableRules>()
    private(set) var stats = ObjectReading<TableStats>()
    /// How the numbers were before. Nil until the columns are read, and where
    /// nothing is said about it.
    private(set) var history: ObjectHistory?
    private(set) var definition = ObjectReading<String>()
    /// The column that the page was opened for, which is marked until the page
    /// is opened for something else.
    private(set) var soughtColumn: String?
    /// Whether the page still has to bring that column into sight.
    private var isSeekingColumn = false
    /// What a function, procedure or trigger uses. Several where tables have
    /// triggers of one name.
    private(set) var routines = ObjectReading<[RoutineInfo]>()
    /// The functions, procedures and triggers that use the table or view. Nil
    /// until the store was asked, and where nothing is said about them.
    private(set) var routinesUsing: StoredRoutines<TableRoutines>?
    /// What is stored about a function, procedure or trigger itself. Nil as
    /// above.
    private(set) var recorded: StoredRoutines<RecordedRoutine>?
    /// The trigger that was clicked, where other tables have one of its name.
    private(set) var chosen: RoutineID?
    /// What `RoutineWording.unexplainedChange(_:_:)` says of each.
    private(set) var unexplainedChanges: [RoutineID: [String]] = [:]
    /// Tells the last comparison from one that ends after it.
    @ObservationIgnored private var comparisonNumber = 0
    /// Lines of `definition`, counted once for a text of any length.
    private(set) var lineCount = 0
    /// When the server was found not to list the object any more.
    private(set) var goneSince: Date?
    /// Why a section is not read while a transaction is open.
    private var waits: [Section: Waiting] = [:]
    /// What was read on the connection of the open transaction.
    private var includingOpenChanges: Set<Section> = []
    /// What was asked for on the other connection while a transaction was
    /// open. It is from before the transaction, and a commit makes it out of
    /// date without another list of the schema.
    @ObservationIgnored private var readBesideTransaction: Set<Section> = []
    /// What failed on that connection the last time.
    private var failedInTransaction: Set<Section> = []
    /// Why the rows were not counted the last time.
    private(set) var uncounted: Evidence.Reason?
    /// Of the last count. Nil when the engine does not tell, or the count
    /// was stopped before it passed a row.
    private(set) var passedRows: PassedRows?
    /// Tells the last count from an earlier one that is still being stopped.
    @ObservationIgnored private var countNumber = 0
    /// Counts of the rows that somebody asked for, the last whole one first
    /// and then a later one that ended early.
    private(set) var counted: [Measurements.Kept] = []
    /// The count that is on the page, from the choice of the way to its end.
    private(set) var rowCount: ReadingModel?
    /// What was just done, or why it could not be.
    var message: String? { said.text }
    private let said = PassingMessage()
    /// One-shot: the definition takes the keyboard.
    var wantsFocus = false
    /// The text that had the keyboard when the definition was asked for.
    @ObservationIgnored private var textWithKeyboard: ObjectIdentifier?
    /// Counts up when the schema was listed again and what is shown may be
    /// out of date. The view that shows the tab then reads it again.
    private(set) var revision = 0

    /// By which the text view keeps the size of its letters.
    @ObservationIgnored let documentID = UUID()
    /// The names and descriptions that people gave the object. Nil for a
    /// routine or a trigger, and where none can be kept.
    let names: AnnotationEditor?
    @ObservationIgnored private let reader: ObjectReader
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let typedIn: @MainActor () -> ObjectIdentifier?
    /// For how long other views are asked after the one of the page. Each has
    /// the limit of a reading of its own besides.
    @ObservationIgnored private let followLimit: Duration
    private let isTransactionOpen: @MainActor () -> Bool
    private let isProduction: @MainActor () -> Bool
    /// Nil where the rows cannot be counted.
    @ObservationIgnored private let newRowCount: (@MainActor (ObjectTabState) -> ReadingModel?)?
    @ObservationIgnored private var readings: [Section: Task<Void, Never>] = [:]
    /// The size and the number of rows. Apart from the readings, so that a
    /// long count can be stopped alone, and a change of the structure leaves
    /// it running.
    @ObservationIgnored private var numbers: Task<Void, Never>?
    @ObservationIgnored private var outdated: Set<Section> = []

    init(
        _ object: SchemaObject, at section: Section, driver: DriverID, database: String, reader: ObjectReader,
        names: AnnotationEditor? = nil, isTransactionOpen: @escaping @MainActor () -> Bool = { false },
        isProduction: @escaping @MainActor () -> Bool = { false }, newRowCount: (@MainActor (ObjectTabState) -> ReadingModel?)? = nil,
        pasteboard: NSPasteboard = .general, followLimit: Duration = .seconds(10),
        now: @escaping @MainActor () -> Date = { Date() },
        typedIn: @escaping @MainActor () -> ObjectIdentifier? = { ObjectTabState.textWithKeyboardNow() }
    ) {
        self.object = object
        self.driver = driver
        self.database = database
        self.reader = reader
        self.names = names
        self.isTransactionOpen = isTransactionOpen
        self.isProduction = isProduction
        self.newRowCount = newRowCount
        self.pasteboard = pasteboard
        self.followLimit = followLimit
        self.now = now
        self.typedIn = typedIn
        self.section = section
        if !readsNumbersItself { uncounted = .readsWholeTable }
        names?.structure = { [weak self] in
            guard let self, let detail = self.detail.value else { return nil }
            return (detail: detail, rules: self.currentRules)
        }
        names?.say = { [weak self] text, isFailure in self?.say(text, isFailure: isFailure) }
    }

    /// A function, procedure or trigger has no columns, keys or numbers. Its
    /// overview says what it uses.
    var hasRows: Bool { object.kind.isRelational }

    /// The clicked one first, and the others as the server lists them.
    var routinesInOrder: [RoutineInfo] {
        let all = routines.value ?? []
        return all.filter { $0.id == chosen } + all.filter { $0.id != chosen }
    }

    var isGone: Bool { goneSince != nil }

    /// Whether the shown section has something to show.
    var hasContent: Bool {
        switch section {
        case .overview: hasRows ? detail.value != nil : routines.value != nil
        case .definition: definition.value != nil
        }
    }

    var isReading: Bool {
        switch section {
        case .overview: isReadingContent || keys.isReading || sources.isReading || rules.isReading || stats.isReading
        case .definition: definition.isReading
        }
    }

    /// Without its answer the shown section has nothing to show.
    var isReadingContent: Bool {
        switch section {
        case .overview: hasRows ? detail.isReading : routines.isReading
        case .definition: definition.isReading
        }
    }

    /// Why the shown section could not be read the last time.
    var failure: QueryFailure? {
        switch section {
        case .overview: hasRows ? detail.failure : routines.failure
        case .definition: definition.failure
        }
    }

    /// While the tab waits for a transaction, an error of the other connection
    /// is most often a time limit behind a lock of that transaction, so the
    /// wait is named and not the error. An error on the connection of the
    /// transaction answers a click on Read Now and is shown.
    var obstacle: Obstacle? {
        if isGone { return .gone }
        if let waiting, failure == nil || !failedInTransaction.contains(section) { return .waiting(waiting) }
        return failure.map(Obstacle.failed)
    }

    /// When the oldest part of the shown section was read. The numbers say
    /// their own time, since they can be older.
    var readAt: Date? {
        switch section {
        case .overview:
            let times: [Date?] = [detail.readAt, keys.readAt, routines.readAt]
            return times.compactMap(\.self).min()
        case .definition:
            return definition.readAt
        }
    }

    /// The engine has foreign keys, and the object can have them.
    var hasForeignKeys: Bool { object.kind == .table && WorkspaceViewModel.hasDiagrams(driver) }

    /// The columns of a view have no key and come from somewhere.
    var hasSources: Bool { object.kind == .view }

    /// Whether the columns have a place for them, also while there is nothing
    /// in it yet.
    var showsSources: Bool { hasSources && !hasNoSources && ViewColumnText.canTell(driver) }

    private var readsRules: Bool { names != nil || ObjectText.hasComments(driver) }

    /// SQLite and libSQL count the rows, and to count those of a view they
    /// have to run it.
    var readsStats: Bool { !(object.kind == .view && ObjectText.countsRows(driver)) }

    /// Whether the numbers come without a click. No row is read for them but
    /// in a SQLite file that is not production, where the count ends after a
    /// second.
    private var readsNumbersItself: Bool {
        !ObjectText.countsRows(driver) || ObjectText.countsOnOpening(driver, isProduction: isProduction())
    }

    /// Whether the rows can be counted on request.
    var canCountRows: Bool { newRowCount != nil && hasRows }

    /// Why the shown section is not read while a transaction is open.
    var waiting: Waiting? { waits[section] }

    /// How what is shown stands to a transaction that is open now: nil
    /// without one, and true when it was read with its changes.
    var includesOpenChanges: Bool? { isTransactionOpen() ? includingOpenChanges.contains(section) : nil }

    /// Changes when the tab may have to be read again.
    var readingKey: ReadingKey { ReadingKey(revision: revision, isTransactionOpen: isTransactionOpen()) }

    struct ReadingKey: Hashable {
        let revision: Int
        let isTransactionOpen: Bool
    }

    // MARK: Comments

    /// Those that came with the last reading: a name must not be compared
    /// with a comment of an earlier one.
    private var currentRules: TableRules? { rules.failure == nil ? rules.value : nil }

    func source(ofColumn name: String) -> String? {
        sources.value.flatMap { ViewColumnText.source(of: name, in: $0, besides: object) }
    }

    /// The table or view that the source of a column is in. Nil also for one
    /// in another database, which this connection has no page for.
    func sourceTable(ofColumn name: String) -> TableRef? {
        guard let table = sources.value?.paths[name]?.steps.last?.table, table.catalog == nil else { return nil }
        return table
    }

    var sourceNotes: [ViewColumnText.Note] {
        if let failure = sources.failure { return [ViewColumnText.notRead(failure.message)] }
        if let found = sources.value { return notes(on: found) }
        guard showsSources, detail.value != nil, !sources.isReading, !leavesSourcesOut, let waiting else { return [] }
        return [ViewColumnText.notRead(ObjectText.reason(for: waiting, keepsContent: false))]
    }

    private func notes(on found: ObjectSources) -> [ViewColumnText.Note] {
        ViewColumnText.notes(on: found, driver, besides: object, isComplete: found.end != nil || !sources.isReading)
    }

    /// Notes of the reading before, for which the page keeps an empty place
    /// until the new ones are known, so that the list does not move up and
    /// down again. They say nothing about the new columns.
    var notesInPlace: [ViewColumnText.Note] {
        sources.isReading ? Array(notesBefore.dropFirst(sourceNotes.count)) : []
    }

    /// Whether a click has to ask for the sources of the columns.
    var offersSources: Bool { showsSources && leavesSourcesOut && sources.value == nil && detail.value != nil && !sources.isReading }

    enum CommentReading: Equatable {
        case text(String)
        case absent
        /// The server did not give it, which says nothing about whether there
        /// is one.
        case notRead
    }

    func comment(ofColumn name: String) -> CommentReading { Self.comment(ofColumn: name, in: currentRules) }

    /// That of the table or view itself.
    var comment: CommentReading { Self.comment(in: currentRules) }

    static func comment(ofColumn name: String, in rules: TableRules?) -> CommentReading {
        guard let rules, rules.unknown?.contains("columns") != true else { return .notRead }
        // Rules name only the columns that have more to tell.
        let column = rules.columns.first { $0.name == name }
        guard column?.unknown?.contains("comment") != true else { return .notRead }
        guard let text = column?.comment, !text.isEmpty else { return .absent }
        return .text(text)
    }

    static func comment(in rules: TableRules?) -> CommentReading {
        guard let text = rules?.comment, rules?.unknown?.contains("comment") != true else { return .notRead }
        return text.isEmpty ? .absent : .text(text)
    }

    /// Why the comment of the table or view itself is missing, once that is
    /// known.
    var whyNoComment: String? {
        comment == .notRead ? whyNoRules(orElse: L("The database did not give it.")) : nil
    }

    /// The same for the comments of all columns.
    var whyNoComments: String? {
        let isGiven = currentRules.map { $0.unknown?.contains("columns") != true } ?? false
        return isGiven ? nil : whyNoRules(orElse: L("The database did not give them."))
    }

    private func whyNoRules(orElse notGiven: String) -> String? {
        guard ObjectText.hasComments(driver), detail.value != nil, !rules.isReading else { return nil }
        if let failure = rules.failure { return failure.message }
        if rules.value == nil, let waiting { return ObjectText.reason(for: waiting, keepsContent: false) }
        return notGiven
    }

    // MARK: The column it was opened for

    /// Where the page has to go.
    struct ColumnGoal: Equatable {
        /// Among the columns on the page.
        let place: Int
        /// False while the comments, or the sources of a view, are still to
        /// come. Both take room above the column and can push it out of sight.
        let isSettled: Bool
    }

    /// Nil without a column to go to, and until it is on the page.
    var columnGoal: ColumnGoal? {
        guard isSeekingColumn, let place = detail.value?.columns.firstIndex(where: { $0.name == soughtColumn }) else { return nil }
        return ColumnGoal(place: place, isSettled: !(detail.isReading || rules.isReading || sources.isReading))
    }

    /// Call it before the section is shown, whose reading says whether the
    /// column is still there. Nil takes the mark away.
    func seek(column: String?) {
        soughtColumn = column
        isSeekingColumn = column != nil
    }

    /// The column is in sight, or the person has turned to another part of the
    /// page.
    ///
    /// Each key and letter calls it, and a value that is set draws the page
    /// again even when it is the same.
    func endSeeking() { if isSeekingColumn { isSeekingColumn = false } }

    // MARK: Reading

    /// Puts a routine first on the page. Nil, from a list that does not say
    /// which one is meant, leaves the page as it is.
    func choose(_ routine: RoutineID?) {
        if let routine { chosen = routine }
    }

    /// Shows a section with what the server says now.
    func show(_ section: Section) {
        // Through `section` it would be read twice.
        let isShown = self.section == section
        if !isShown { self.section = section }
        if section == .definition {
            wantsFocus = true
            textWithKeyboard = typedIn()
        }
        if isShown || !isReading { read() }
    }

    /// Reads the shown section unless it is there and up to date. Nobody
    /// asked for it, so nothing is read while the tab waits for the end of a
    /// transaction.
    func readIfNeeded() {
        if !isTransactionOpen() {
            outdated.formUnion(waits.keys)
            outdated.formUnion(includingOpenChanges)
            outdated.formUnion(readBesideTransaction)
            waits = [:]
            includingOpenChanges = []
            readBesideTransaction = []
        }
        guard waiting == nil, !isGone else { return }
        let isOutdated = outdated.remove(section) != nil
        guard isOutdated || !(hasContent || isReading) else { return }
        // The rows are not counted again for a change of the structure, nor
        // is a count begun again that took too long.
        let isCountSettled = stats.value != nil || uncounted == .tookTooLong
        start(
            .apart, withStats: !isOutdated || !isCountSettled || !ObjectText.countsRows(driver),
            withSources: !hasAskedForSources || !isProduction() || !ViewColumnText.canTell(driver)
        )
    }

    /// Reads the shown section again, because somebody asked for it. What it
    /// shows stays until then. While the tab waits for a transaction it is
    /// read on the connection of that one, which sees what it changed.
    func read() { start(accessWhenAsked, withStats: true, withSources: true) }

    private var accessWhenAsked: ObjectReader.Access {
        waiting != nil && isTransactionOpen() ? .inTransaction : .apart
    }

    private func start(_ access: ObjectReader.Access, withStats: Bool, withSources: Bool) {
        let section = section, withStats = withStats && readsStats && readsNumbersItself
        outdated.remove(section)
        // Noted before the answer: the transaction can end while the server
        // still reads what was there before.
        if access == .apart, isTransactionOpen() {
            readBesideTransaction.insert(section)
        } else {
            readBesideTransaction.remove(section)
        }
        // Of a reading that is interrupted here, those before it still count.
        if !sources.isReading { notesBefore = sourceNotes }
        stopReading(section, withStats: withStats)
        said.clear()
        // It can have been marked as production since the page was opened.
        if !readsNumbersItself, stats.value == nil, uncounted == nil { uncounted = .readsWholeTable }
        switch section {
        case .overview where !hasRows:
            routines.begin()
        case .overview:
            detail.begin()
            if hasForeignKeys { keys.begin() }
            if hasSources {
                leavesSourcesOut = !withSources
                if withSources { sources.begin() }
            }
            if readsRules { rules.begin() }
            if withStats { stats.begin() }
        case .definition:
            definition.begin()
        }
        readings[section] = Task { [weak self] in
            guard let self else { return }
            switch section {
            case .overview where !self.hasRows: await self.readRoutine(access)
            case .overview: await self.readOverview(access, withStats: withStats)
            case .definition: await self.readDefinition(access)
            }
        }
    }

    /// The schema was listed again, by the user or after a statement that
    /// changed it.
    func schemaWasListed(_ listing: Listing = .unknown) {
        switch listing {
        case .gone:
            // Asked for by its name, it would only be an error.
            close()
            goneSince = now()
            waits = [:]
            outdated = []
            return
        case .listed:
            goneSince = nil
        case .unknown:
            break
        }
        outdated = Set(Section.allCases)
        if isTransactionOpen() { waits = [.overview: .changed, .definition: .changed] }
        revision += 1
    }

    /// Puts on the page what a count of the rows takes. It begins with another
    /// click there.
    func countRows() {
        guard rowCount == nil, let model = newRowCount?(self) else { return }
        model.onEnd = { [weak self] result, columns, isKept in self?.note(result, columns, isKept: isKept) }
        rowCount = model
    }

    /// Takes the count off the page, and ends it when it still runs.
    func closeRowCount() {
        rowCount?.close()
        rowCount = nil
    }

    private func note(_ result: ReadingResult, _ columns: [ColumnInfo]?, isKept: Bool) {
        guard let number = result.number(.rows) else { return }
        let kept = Measurements.Kept(number: number, tableMark: columns.map(Measurements.mark(of:)), isStored: isKept)
        counted = CountedRows.latest(counted + [kept], now: now())
        // The columns were read with the count, so those on the page are the
        // older ones.
        if let shown = detail.value, kept.hasChanged(since: shown.columns) {
            outdated.insert(.overview)
            revision += 1
        }
    }

    /// Ends the reading of a tab that is closed.
    func close() {
        for section in Section.allCases { stopReading(section, withStats: true) }
        closeRowCount()
    }

    func waitUntilRead() async {
        await readings[section]?.value
        if section == .overview { await numbers?.value }
    }

    private func stopReading(_ section: Section, withStats: Bool) {
        readings.removeValue(forKey: section)?.cancel()
        markStopped(section, withStats: withStats)
    }

    private func markStopped(_ section: Section, withStats: Bool) {
        switch section {
        case .overview:
            routines.stop()
            detail.stop()
            keys.stop()
            sources.stop()
            rules.stop()
            guard withStats else { return }
            numbers?.cancel()
            stats.stop()
        case .definition:
            definition.stop()
        }
    }

    /// One after another, since they share a connection. The comments of the
    /// columns take several statements, so the numbers come before them, but
    /// not where the rows are counted for them, which can take long.
    private func readOverview(_ access: ObjectReader.Access, withStats: Bool) async {
        let reader = reader, object = object, ref = object.ref
        // It comes on the page with the columns, so that it does not push
        // them down later.
        async let recorded = reader.history(object)
        async let kept = reader.counted(object)
        let columns = await Self.outcome { try await reader.detail(ref, access) }
        guard !Task.isCancelled else { return }
        switch columns {
        case .success(let found):
            // SQLite answers for a table that does not exist with no columns.
            if found.columns.isEmpty, await noteIfGone(.overview, access) { return }
            let (told, known) = await (recorded, kept)
            guard !Task.isCancelled else { return }
            if history != told { history = told }
            // Those of this tab may not be stored.
            if let known { counted = CountedRows.latest(known + counted, now: now()) }
            noteRead(.overview, access)
            sources.clear()
            detail.finish(found, at: now())
            if let soughtColumn, !found.columns.contains(where: { $0.name == soughtColumn }) { seek(column: nil) }
        case .failure(let failure):
            if await noteIfGone(.overview, access) { return }
            guard !Task.isCancelled else { return }
            fail(.overview, failure, access)
            markStopped(.overview, withStats: withStats)
            noteUnseen(.overview, access)
            return
        case .stopped(let failure):
            fail(.overview, failure, access)
            return markStopped(.overview, withStats: withStats)
        case .refused:
            return wait(.noConnection, in: .overview)
        }
        if hasForeignKeys {
            let touching = await Self.outcome { try await reader.foreignKeys(ref, access) }
            guard !Task.isCancelled else { return }
            switch touching {
            case .success(let found): keys.finish(ObjectKeys(found, of: ref), at: now())
            case .failure(let failure):
                keys.fail(failure)
                noteUnseen(.overview, access)
            case .stopped(let failure):
                keys.fail(failure)
                if readsRules { rules.fail(failure) }
                return markStopped(.overview, withStats: withStats)
            case .refused: return wait(.noConnection, in: .overview)
            }
        }
        let countsRows = ObjectText.countsRows(driver)
        if withStats, !countsRows {
            readNumbers(access)
            await numbers?.value
            // Not while the rest is not wanted any more: without a
            // connection, or when the person ended the wait for it.
            guard !Task.isCancelled, rules.isReading || sources.isReading else { return }
        }
        if readsRules {
            let told = await Self.outcome { try await reader.rules(ref, access) }
            guard !Task.isCancelled else { return }
            switch told {
            case .success(let found?): rules.finish(found, at: now())
            case .success(nil): rules.stop()
            case .failure(let failure):
                rules.fail(failure)
                noteUnseen(.overview, access)
            case .stopped(let failure):
                rules.fail(failure)
                if sources.isReading { sources.fail(failure) }
                return markStopped(.overview, withStats: withStats)
            case .refused: return wait(.noConnection, in: .overview)
            }
        }
        if withStats, countsRows { readNumbers(access) }
        // The last, since views that read many others take the longest.
        if sources.isReading { await readSources(access) }
    }

    /// Shows the sources of the page's own view as soon as they are known, and
    /// makes their paths longer with each other view that answers. One that
    /// does not takes nothing away.
    private func readSources(_ access: ObjectReader.Access) async {
        let reader = reader, object = object
        hasAskedForSources = true
        let told = await Self.outcome { try await reader.sources(object, false, access) }
        guard !Task.isCancelled else { return }
        let own: ViewColumns
        switch told {
        case .success(let columns?): own = columns
        case .success(nil):
            hasNoSources = true
            return sources.stop()
        case .failure(let failure):
            sources.fail(failure)
            return noteUnseen(.overview, access)
        case .stopped(let failure): return sources.fail(failure)
        case .refused(.noConnectionOfItsOwn):
            return sources.fail(QueryFailure(message: ViewColumnText.noConnectionOfItsOwn))
        case .refused:
            // Nothing was sent, so the page still has its question.
            hasAskedForSources = false
            return wait(.noConnection, in: .overview)
        }
        let kinds = await reader.listed(object)
        guard !Task.isCancelled else { return }
        var paths = ViewColumnPaths(of: TableRef(database: object.database, name: object.name), own, kinds: kinds)
        sources.add(ObjectSources(paths), at: now())
        let deadline = ContinuousClock.now + followLimit
        var end: ObjectSources.End?
        // The connection can be labelled Production while a view is asked.
        while end == nil, !isProduction(), let next = paths.next, ContinuousClock.now < deadline {
            let other = SchemaObject(kind: .view, name: next.name, database: next.database, catalog: object.catalog)
            let told = await Self.outcome { try await reader.sources(other, true, access) }
            guard !Task.isCancelled else { return }
            switch told {
            case .success(let columns):
                paths.add(columns ?? ViewColumns(gap: .notSupported))
                sources.add(ObjectSources(paths), at: now())
            // The next one would most likely wait as long.
            case .failure(let failure), .stopped(let failure): end = .failed(next, reason: failure.message)
            case .refused(.noConnectionOfItsOwn): end = .failed(next, reason: ViewColumnText.noConnectionOfItsOwn)
            case .refused: end = .done
            }
        }
        // Without a view that is left to ask, the label holds nothing back.
        let last = end ?? (paths.next != nil && isProduction() ? .production : .done)
        sources.finish(ObjectSources(paths, end: last), at: now())
    }

    private func readNumbers(_ access: ObjectReader.Access) {
        numbers?.cancel()
        uncounted = nil
        passedRows = nil
        countNumber += 1
        stats.begin()
        let number = countNumber
        // It comes after the count was stopped, so it is not waited for.
        let report: @Sendable (Int64, Bool) -> Void = { [weak self] count, isComplete in
            Task { @MainActor [weak self] in self?.notePassed(count, isComplete: isComplete, inCount: number) }
        }
        numbers = Task { [weak self] in
            guard let self else { return }
            let reader = self.reader, ref = self.object.ref
            let found = await Self.outcome {
                try await RowCounting.$report.withValue(report) { try await reader.stats(ref, access) }
            }
            guard !Task.isCancelled else { return }
            switch found {
            case .success(let numbers):
                self.stats.finish(numbers, at: self.now())
            case .failure(let failure):
                self.stats.fail(failure)
                self.noteUnseen(.overview, access)
            case .stopped(let failure):
                self.stats.fail(failure)
                if self.rules.isReading { self.rules.fail(failure) }
                if self.sources.isReading { self.sources.fail(failure) }
            case .refused(.transactionIsOpen):
                self.wait(.noConnection, in: .overview)
            case .refused(let refusal):
                self.stats.stop()
                self.uncounted = refusal == .countTookTooLong ? .tookTooLong : .onlyWhenAsked
            }
        }
    }

    private func notePassed(_ count: Int64, isComplete: Bool, inCount number: Int) {
        guard number == countNumber, count > 0 || isComplete else { return }
        passedRows = PassedRows(count: count, isComplete: isComplete, readAt: now())
    }

    /// What the server says of a function, procedure or trigger. What the store
    /// has beside it comes from `readStored()`.
    private func readRoutine(_ access: ObjectReader.Access) async {
        let reader = reader, object = object
        let told = await Self.outcome { try await reader.routine(object, access) }
        guard !Task.isCancelled else { return }
        switch told {
        case .success(let found):
            if found.isEmpty, await noteIfGone(.overview, access) { return }
            guard !Task.isCancelled else { return }
            noteRead(.overview, access)
            routines.finish(found, at: now())
            await findUnexplainedChanges()
        case .failure(let failure):
            if await noteIfGone(.overview, access) { return }
            guard !Task.isCancelled else { return }
            fail(.overview, failure, access)
            noteUnseen(.overview, access)
        case .stopped(let failure):
            fail(.overview, failure, access)
        case .refused:
            wait(.noConnection, in: .overview)
        }
    }

    /// Reads what BerryDB has stored about functions, procedures and triggers.
    /// Apart from the other readings, which never wait for it.
    func readStored() async {
        let reader = reader, object = object
        if hasRows {
            let found = await reader.routinesUsing(object)
            guard !Task.isCancelled else { return }
            routinesUsing = found
        } else {
            let found = await reader.recorded(object)
            guard !Task.isCancelled else { return }
            recorded = found
            await findUnexplainedChanges()
        }
    }

    /// The server and the store answer in either order. Texts are compared for
    /// it, so not on the main actor.
    private func findUnexplainedChanges() async {
        comparisonNumber += 1
        let number = comparisonNumber, routines = routines.value ?? [], recorded = recorded?.value
        let found = try? await offMainActor {
            Dictionary(routines.map { ($0.id, RoutineWording.unexplainedChange($0, recorded)) }, uniquingKeysWith: { first, _ in first })
        }
        guard let found, number == comparisonNumber else { return }
        unexplainedChanges = found
    }

    private func readDefinition(_ access: ObjectReader.Access) async {
        let reader = reader, object = object
        let text = await Self.outcome { try await reader.definition(object, access) }
        guard !Task.isCancelled else { return }
        switch text {
        case .success(let found):
            // libSQL answers for an object that does not exist with no text.
            if found.isEmpty, await noteIfGone(.definition, access) { return }
            guard !Task.isCancelled else { return }
            noteRead(.definition, access)
            // Somebody types elsewhere by now: a slow server must not take the
            // keyboard from there.
            if let other = typedIn(), other != textWithKeyboard { wantsFocus = false }
            lineCount = Self.lines(in: found)
            definition.finish(found, at: now())
        case .failure(let failure):
            if await noteIfGone(.definition, access) { return }
            guard !Task.isCancelled else { return }
            fail(.definition, failure, access)
            noteUnseen(.definition, access)
        case .stopped(let failure):
            fail(.definition, failure, access)
        case .refused:
            wait(.noConnection, in: .definition)
        }
    }

    private func noteRead(_ section: Section, _ access: ObjectReader.Access) {
        goneSince = nil
        waits[section] = nil
        if access == .inTransaction {
            includingOpenChanges.insert(section)
        } else {
            includingOpenChanges.remove(section)
        }
    }

    private func fail(_ section: Section, _ failure: QueryFailure, _ access: ObjectReader.Access) {
        if access == .inTransaction { failedInTransaction.insert(section) } else { failedInTransaction.remove(section) }
        switch section {
        case .overview where !hasRows: routines.fail(failure)
        case .overview: detail.fail(failure)
        case .definition: definition.fail(failure)
        }
    }

    private func wait(_ reason: Waiting, in section: Section) {
        markStopped(section, withStats: true)
        waits[section] = reason
    }

    /// While a transaction is open, a failure on another connection can be
    /// its doing: it holds a lock on what it changed.
    private func noteUnseen(_ section: Section, _ access: ObjectReader.Access) {
        if access == .apart, isTransactionOpen() { waits[section] = .unseen }
    }

    /// Whether the server says that it does not list the object. When it
    /// does not answer, that is not known, and the failure before it counts.
    /// Another connection than that of an open transaction cannot say it
    /// either: the transaction may have made the object.
    private func noteIfGone(_ section: Section, _ access: ObjectReader.Access) async -> Bool {
        let reader = reader, object = object
        let answer = await Self.outcome { try await reader.isListed(object, access) }
        guard !Task.isCancelled, case .success(let isListed) = answer, !isListed else { return false }
        if access == .apart, isTransactionOpen() {
            wait(.unseen, in: section)
        } else {
            markStopped(section, withStats: true)
            goneSince = now()
        }
        return true
    }

    private enum Outcome<Value: Sendable>: Sendable {
        case success(Value)
        case failure(QueryFailure)
        /// The person ended the wait for the connection. No other question
        /// follows, since it would wait there as well.
        case stopped(QueryFailure)
        /// Nothing was sent.
        case refused(ObjectReader.Refusal)
    }

    private static func outcome<Value: Sendable>(
        of read: @Sendable () async throws -> Value
    ) async -> Outcome<Value> {
        do {
            return .success(try await read())
        } catch ObjectReader.Refusal.waitWasStopped {
            return .stopped(QueryFailure(DriverError.cancelled))
        } catch let refusal as ObjectReader.Refusal {
            return .refused(refusal)
        } catch DriverError.cancelled {
            // The reader says with a refusal that a person ended the wait. So
            // this is a statement that took too long and was ended for it.
            return .failure(QueryFailure(message: L("The server did not answer in time.")))
        } catch let error as CancellationError {
            return .failure(QueryFailure(message: DiagramText.reason(for: error)))
        } catch {
            return .failure(QueryFailure(error))
        }
    }

    /// The text view that has the keyboard, or that of the field that has it.
    private static func textWithKeyboardNow() -> ObjectIdentifier? {
        guard let text = NSApp?.keyWindow?.firstResponder as? NSTextView else { return nil }
        return ObjectIdentifier(text)
    }

    /// As the editor numbers them.
    static func lines(in text: String) -> Int { LineStartIndex(text as NSString).lineCount }

    // MARK: The definition as text

    var canCopy: Bool { definition.value?.isEmpty == false }

    func copyDefinition() {
        guard let text = definition.value else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        say(L("Definition copied."))
    }

    /// `chooseFile` shows the save panel and returns nil when it is
    /// cancelled.
    func saveDefinition(chooseFile: @MainActor (String) -> URL? = { ExportPanel.chooseFile(named: $0, fileExtension: "sql") }) {
        guard let text = definition.value else { return }
        guard let url = chooseFile(object.name) else { return }
        do {
            // A script ends with a line break, or the next one joined to it
            // would go on in its last line.
            let script = text.hasSuffix("\n") ? text : text + "\n"
            try Data(script.utf8).write(to: url, options: .atomic)
            say(L("Saved as \(url.lastPathComponent)."))
        } catch {
            say(error.localizedDescription, isFailure: true)
        }
    }

    /// Says it at the bottom of the tab for a time.
    func say(_ text: String, isFailure: Bool = false) { said.say(text, isFailure: isFailure) }
}
