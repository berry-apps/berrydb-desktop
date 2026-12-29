import BerryGraph
import BerryStore
import Foundation
import Observation

/// What was found in the database, and what of it is open on the screen. The
/// window keeps it: the view and its state are gone while another tab is in
/// front.
@MainActor
@Observable
final class FindingsModel {
    enum Filter: CaseIterable {
        case open, answered, setAside, noLongerFound

        fileprivate init(_ item: FindingsReport.Item) {
            self = switch item.state {
            case .open: .open
            case .answered: .answered
            case .setAside: .setAside
            }
        }
    }

    /// Every row of the list by what it is about, so that no two of them have
    /// one identity.
    enum RowID: Hashable {
        case unchecked
        /// The checks that this kind of database cannot have.
        case notForEngine
        case check(Finding.Check)
        case finding(Finding.ID)
        case rest(Finding.Check)
        /// A text that stands without a finding: an answer that lost its own, or
        /// what was decided about a relationship.
        case lost(Finding.ID)
        case queries
        /// By the `place` of the insight.
        case query(String)
        /// A table by its size. It can be among those that nothing reads too.
        case sized(SchemaObjectKey)
        /// The line above the tables that nothing reads, one of them, and the
        /// way to all of them.
        case unreadTables
        case unread(SchemaObjectKey)
        case allUnread
        /// A relationship whose rows only a reading can tell about, which can
        /// have a finding too, and the way to all of them.
        case toCheck(RelationshipPlace)
        case allToCheck
    }

    /// What one check found, in one line.
    struct Heading {
        let check: Finding.Check
        /// Those in the list, of all that the check found.
        let count: Int, total: Int
        /// Those in the list that one reason can set aside: open, and without
        /// a text of anybody that it would replace.
        let withoutText: [FindingsReport.Item]
    }

    enum Row: Identifiable {
        case heading(Heading)
        /// `isAlone` for one that stands in place of the heading of its check.
        case finding(FindingsReport.Item, isAlone: Bool)
        /// The way to all of them, with their number.
        case rest(Finding.Check, count: Int)
        case toCheck(RowsToCheck.Item)
        /// The same for these.
        case allToCheck(count: Int)

        var id: RowID {
            switch self {
            case .heading(let heading): .check(heading.check)
            case .finding(let item, _): .finding(item.finding.id)
            case .rest(let check, _): .rest(check)
            case .toCheck(let item): .toCheck(RelationshipPlace(item))
            case .allToCheck: .allToCheck
            }
        }

        /// Nil for one that is about no relationship.
        var place: RelationshipPlace? {
            switch self {
            case .finding(let item, _): RelationshipPlace(item.finding)
            case .toCheck(let item): RelationshipPlace(item)
            case .heading, .rest, .allToCheck: nil
            }
        }
    }

    struct Section: Identifiable {
        let group: Finding.Group
        let rows: [Row]

        var id: Finding.Group { group }
    }

    /// An answer whose finding is gone, and the one that it may belong to now.
    struct Lost: Identifiable {
        let entry: SchemaAnnotation
        let candidate: Finding?

        var id: RowID { .lost(Finding.ID(place: entry.place, field: entry.field)) }
    }

    /// What people decided about one or several targets of the same columns.
    struct Decided: Identifiable {
        let entry: SchemaAnnotation
        var standing: [RelationshipDecisions.Standing] = []
        var unsettled: [RelationshipDecisions.Unsettled] = []

        var id: RowID { .lost(Finding.ID(place: entry.place, field: entry.field)) }

        /// One for each entry, in the order they have.
        static func all(_ standing: [RelationshipDecisions.Standing]) -> [Decided] {
            group(standing, \.entry) { Decided(entry: $0, standing: $1) }
        }

        static func all(_ unsettled: [RelationshipDecisions.Unsettled]) -> [Decided] {
            group(unsettled, \.entry) { Decided(entry: $0, unsettled: $1) }
        }

        private static func group<Line>(
            _ lines: [Line], _ entry: (Line) -> SchemaAnnotation, _ made: (SchemaAnnotation, [Line]) -> Decided
        ) -> [Decided] {
            var places: [RowID: Int] = [:], groups: [(entry: SchemaAnnotation, lines: [Line])] = []
            for line in lines {
                let own = entry(line), id = RowID.lost(Finding.ID(place: own.place, field: own.field))
                if let place = places[id] {
                    groups[place].lines.append(line)
                } else {
                    places[id] = groups.count
                    groups.append((entry: own, lines: [line]))
                }
            }
            return groups.map { made($0.entry, $0.lines) }
        }
    }

    /// The readings of one kind. Only the answer of the last one that began
    /// counts: an earlier one can end after it, and one for the connection
    /// before knows nothing of this one.
    private struct Readings {
        private var last = 0
        private(set) var current: Int?

        mutating func begin() -> Int {
            last += 1
            current = last
            return last
        }

        mutating func end(_ number: Int) { if number == current { current = nil } }
        mutating func callOff() { current = nil }
    }

    /// How many findings of one check are listed before all are asked for. Of
    /// more than this in the whole list a person can search by table.
    static let firstRows = 20

    /// What is typed about the findings.
    let answers: FindingAnswerEditor
    /// Hears that rows can have left the list, or were opened or closed.
    @ObservationIgnored var onArrange: @MainActor () -> Void = {}
    /// Whether the rows of the open database can be read. Without it none are
    /// listed to check.
    @ObservationIgnored var canReadRows: @MainActor () -> Bool = { false }
    private(set) var report: FindingsReport? { didSet { sortOut() } }
    @ObservationIgnored private var found: [Finding.Check: [FindingsReport.Item]] = [:]
    /// Made once for a report, since it is compared whenever the screen
    /// changes.
    @ObservationIgnored private var openFindings: [Finding] = []
    /// Why the last reading gave none. An earlier report stays.
    private(set) var failure: String?
    /// Whether there was an answer, also that there is nothing to check.
    private(set) var hasLoaded = false
    private(set) var queries: InsightsReport?
    /// The insight that was hidden last, for the way back.
    private(set) var hiddenQuery: Insight?
    private var readings = Readings()
    private var queryReadings = Readings()

    private(set) var sections: [Section] = []
    /// The relationships whose rows only a reading can tell about, as far as
    /// they are listed.
    private(set) var toCheck: [Row] = []
    private(set) var lost: [Lost] = []
    /// What was decided about relationships, for the filter: what does not
    /// count beside the open findings, and what counts beside the answers.
    private(set) var decided: [Decided] = []
    @ObservationIgnored private var allDecided: [Filter: [Decided]] = [:]
    /// For a finding the answer that lost its own, and that may belong here.
    private(set) var offers: [Finding.ID: SchemaAnnotation] = [:]
    private(set) var counts: [Filter: Int] = [:]
    /// Whether tables of one name can be meant, so that a schema is named.
    private(set) var hasSeveralSchemas = false

    var filter = Filter.open { didSet { if filter != oldValue { arrange() } } }
    var search = "" {
        didSet {
            guard search != oldValue else { return }
            if search != searchedTable { searchedTable = nil }
            if !isSearching { closedInSearch = [] }
            arrange()
        }
    }
    var selection: RowID? {
        didSet {
            if selection != oldValue { hasScrolled = false }
        }
    }
    /// How often a finding opened by itself, which moves the rows below it down
    /// and can take the selected one out of sight. One that opens after the
    /// person has scrolled is not counted.
    private(set) var timesPushed = 0
    /// Whether the person looked at another part of the list since a row was
    /// selected, or since a check in it was closed.
    @ObservationIgnored var hasScrolled = false
    private(set) var open = FindingsModel.openAtFirst
    /// A search opens the checks that have what it found.
    private var closedInSearch: Set<RowID> = []
    private var whole: Set<Finding.Check> = []
    /// The search is for this very table and not for each one with these
    /// letters in its name, until a person types.
    private var searchedTable: String?

    /// What the part about sizes shows, which is kept with the rest.
    var showsGrown = false { didSet { dropHiddenSelection() } }
    private var showsAllUnread = false
    private var showsAllToCheck = false

    /// What can stop work is seen without a click.
    private static let openAtFirst = Set(Finding.Group.stopsWork.checks.map { RowID.check($0) })

    var isLoading: Bool { readings.current != nil }
    var isLoadingQueries: Bool { queryReadings.current != nil }
    var isSearching: Bool { !wanted.isEmpty }
    var canSearch: Bool { isSearching || counts[filter, default: 0] > Self.firstRows || allToCheck.count > Self.firstRows }
    private var wanted: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(answers: FindingAnswerEditor = FindingAnswerEditor()) {
        self.answers = answers
        answers.onOpen = { [weak self] in self?.reveal($0) }
    }

    // MARK: Reading

    /// - Parameter read: gives what is found quickly for `false`, and all of it
    ///   for `true`.
    func load(_ read: (_ isWhole: Bool) async throws -> FindingsReport?) async {
        let number = readings.begin()
        defer { readings.end(number) }
        do {
            let first = try await read(false)
            guard isCurrent(number, readings) else { return }
            // An earlier report has the rest already, and stays until then.
            if report == nil || first?.pending.isEmpty != false { show(first) }
            guard first?.pending.isEmpty == false else { return }
            let all = try await read(true)
            guard isCurrent(number, readings) else { return }
            show(all)
        } catch {
            guard isCurrent(number, readings), !(error is CancellationError) else { return }
            failure = FindingsText.failure(error)
            hasLoaded = true
            answers.listWasRead()
        }
    }

    private func isCurrent(_ number: Int, _ readings: Readings) -> Bool { !Task.isCancelled && number == readings.current }

    private func show(_ report: FindingsReport?) {
        self.report = report
        failure = nil
        hasLoaded = true
        let before = shownRows, places = toCheck.map(\.id), selected = selection, isElsewhere = hasScrolled
        arrange()
        answers.listWasRead()
        if openWhatWasCounted(selected), !isElsewhere { timesPushed += 1 }
        guard selection == nil, let selected else { return }
        if case .toCheck(let place) = selected {
            // The finding stands in another part of the list, and the person
            // goes on with the relationships as long as there are any.
            guard !isElsewhere else { return }
            let next = Self.row(inPlaceOf: selected, in: places, now: toCheck.map(\.id))
            selection = next ?? openFindings.first(where: place.isFound).map { RowID.finding($0.id) }
            dropHiddenSelection()
        } else {
            // Once a finding was answered it leaves the list.
            selection = Self.row(inPlaceOf: selected, in: before, now: shownRows)
        }
    }

    /// A relationship whose count found something leaves the list of those to
    /// check, and its finding is open in its stead. The row is forgotten then,
    /// so that a finding that a person closes stays closed.
    ///
    /// - Parameter selected: its row counts as an open one.
    /// - Returns: whether there was one.
    private func openWhatWasCounted(_ selected: RowID?) -> Bool {
        guard let listed = report?.rowsToCheck.items else { return false }
        var isOpened = false
        for case .toCheck(let place) in open.union([selected].compactMap(\.self)) {
            guard !listed.contains(where: { RelationshipPlace($0) == place }), let found = openFindings.first(where: place.isFound) else { continue }
            open.remove(.toCheck(place))
            setOpen(.finding(found.id), true)
            isOpened = true
        }
        return isOpened
    }

    /// The row that stands where `row` was before it left the list, which is
    /// the last one where none follows.
    private static func row(inPlaceOf row: RowID, in before: [RowID], now: [RowID]) -> RowID? {
        guard let place = before.firstIndex(of: row) else { return nil }
        let left = Set(now)
        guard let last = before[..<place].last(where: left.contains), let index = now.firstIndex(of: last) else { return now.first }
        return index + 1 < now.count ? now[index + 1] : last
    }

    private var shownRows: [RowID] {
        let found = filter == .noLongerFound ? lost.map(\.id) : sections.flatMap { $0.rows.map(\.id) }
        return filter == .open ? decided.map(\.id) + found : found + decided.map(\.id)
    }

    /// Opens the field for an answer, or for the reason to set `items` aside.
    func write(about items: [FindingsReport.Item], setsAside: Bool) {
        answers.write(about: items, setsAside: setsAside)
    }

    /// Opens the field again with what was typed, for the finding as it is now.
    func bringBack(_ typed: FindingAnswerEditor.Draft) {
        answers.bringBack(typed, to: typed.items.first.flatMap { item in report?.items.first { $0.id == item.id } })
    }

    private func reveal(_ row: RowID) {
        for row in [heading(of: row), row] { if let row, !isOpen(row) { setOpen(row, true) } }
        if shownRows.contains(row) { selection = row }
    }

    /// The draft whose row is closed, or was taken away by the filter, the
    /// search or a new reading. What was typed stays in sight, and so does the
    /// question which of two texts stays.
    var strayDraft: FindingAnswerEditor.Draft? {
        guard let draft = answers.draft, draft.isTyped || answers.conflict != nil else { return nil }
        return isInSight(draft) ? nil : draft
    }

    /// The same for what can be brought back.
    var strayTyped: [FindingAnswerEditor.Draft] { answers.typedBefore.filter { !isInSight($0) } }

    private func isInSight(_ draft: FindingAnswerEditor.Draft) -> Bool {
        guard let row = draft.row else { return true }
        if case .finding = row, !isOpen(row) { return false }
        return filter != .noLongerFound && sections.contains { $0.rows.contains { $0.id == row } }
    }

    func loadQueries(_ read: () async -> InsightsReport) async {
        let number = queryReadings.begin()
        defer { queryReadings.end(number) }
        let read = await read()
        guard isCurrent(number, queryReadings) else { return }
        queries = read
        dropHiddenSelection()
    }

    func dismissQuery(_ id: String) {
        guard let queries, let insight = queries.insights.first(where: { $0.id == id }) else { return }
        self.queries = queries.with(queries.insights.filter { $0.id != id })
        hiddenQuery = insight
        dropHiddenSelection()
    }

    /// Lists it again without another EXPLAIN. A reading in between has left it
    /// out.
    func bringBackQuery() {
        guard let insight = hiddenQuery else { return }
        hiddenQuery = nil
        if let queries, queries.queriesRead > 0 { self.queries = queries.with(queries.insights.filter { $0.place != insight.place } + [insight]) }
        _ = show(query: insight.place)
    }

    func forgetHiddenQuery() { hiddenQuery = nil }

    /// For another connection.
    func reset() {
        readings.callOff()
        queryReadings.callOff()
        answers.discard()
        report = nil
        failure = nil
        hasLoaded = false
        (queries, hiddenQuery) = (nil, nil)
        filter = .open
        search = ""
        selection = nil
        open = Self.openAtFirst
        whole = []
        (showsGrown, showsAllUnread, showsAllToCheck) = (false, false, false)
        arrange()
    }

    /// What the assistant is given of the screen: what is open, whatever the
    /// filter and the search show.
    var forAssistant: ToolScreens.Insights {
        var shown = ToolScreens.Insights()
        shown.findings = openFindings
        shown.answered = counts[.answered, default: 0] - (allDecided[.answered]?.count ?? 0)
        shown.confirmed = report?.relationships?.standing.count { $0.isConfirmed && !$0.isDeclared } ?? 0
        shown.setAside = counts[.setAside, default: 0]
        shown.coverage = report?.coverage
        shown.list = queries?.insights ?? []
        shown.workloadSkipped = queries?.workloadSkipped
        shown.isHistoryUnread = queries?.historyFailure != nil
        shown.queriesWithoutPlan = queries.map { $0.queries - $0.queriesRead } ?? 0
        shown.isLoading = isLoadingQueries || queries == nil
        switch selection {
        case .finding(let id): shown.selectedFinding = id
        case .query(let place): shown.selectedPlace = place
        case .unchecked, .notForEngine, .check, .rest, .lost, .queries, .sized, .unreadTables, .unread, .allUnread, .toCheck, .allToCheck, nil: break
        }
        return shown
    }

    // MARK: Opening

    func isOpen(_ row: RowID) -> Bool {
        if isSearching, case .check = row { return !closedInSearch.contains(row) }
        return open.contains(row)
    }

    /// The row about `place`. Nil when it is not in the list, or not open.
    ///
    /// - Parameter row: the only one that counts, since several can be about one
    ///   relationship. Nil for the first of them.
    func openRow(of place: RelationshipPlace, in row: RowID? = nil) -> RowID? {
        (sections.flatMap(\.rows) + toCheck).first { ($0.id == row || row == nil) && isOpen($0.id) && $0.place == place }?.id
    }

    /// Whether nobody closed the row about `place`, also while a filter or a
    /// search hides it.
    func holdsRow(of place: RelationshipPlace, in row: RowID? = nil) -> Bool {
        if case .toCheck(_)? = row {
            return row.map { open.contains($0) } == true && report?.rowsToCheck.items.contains { RelationshipPlace($0) == place } == true
        }
        return report?.items.contains { item in
            let own = RowID.finding(item.finding.id)
            return (own == row || row == nil) && open.contains(own) && isOpen(.check(item.finding.check)) && RelationshipPlace(item.finding) == place
        } == true
    }

    func setOpen(_ row: RowID, _ isOpen: Bool) {
        if isOpen, case .finding(let id) = row, let check = id.field.check {
            // What a person opened stays in sight. One that stands alone now
            // has a heading once the check finds another, and after a search
            // it can be behind the first rows.
            open.insert(.check(check))
            closedInSearch.remove(.check(check))
            if isSearching { whole.insert(check) }
        }
        if isSearching, case .check = row {
            if isOpen { closedInSearch.remove(row) } else { closedInSearch.insert(row) }
        } else if isOpen {
            open.insert(row)
        } else {
            open.remove(row)
        }
        arrange()
    }

    /// A click, which selects the row too.
    func click(_ row: RowID) {
        selection = row
        _ = use(row)
    }

    /// A click or Return. False where there is nothing to open in the list.
    func use(_ row: RowID) -> Bool {
        switch row {
        case .unchecked, .notForEngine, .check, .finding, .queries, .unreadTables, .toCheck:
            setOpen(row, !isOpen(row))
        case .rest(let check):
            let next = shown(check).dropFirst(Self.firstRows).first
            whole.insert(check)
            arrange()
            selection = next.map { .finding($0.finding.id) }
        case .allUnread:
            showsAllUnread = true
            selection = report?.sizes?.unread.dropFirst(Self.firstRows).first.map { .unread($0.table) }
        case .allToCheck:
            showsAllToCheck = true
            arrange()
            selection = toCheck.dropFirst(Self.firstRows).first?.id
        case .lost, .query, .sized, .unread: return false
        }
        return true
    }

    /// Return on a row. It leads back into a field that is open there, and what
    /// is typed stays what it is. On a finding that is open it goes on to its
    /// text, or to an answer where it has none.
    func activate(_ row: RowID) -> Bool {
        if let draft = answers.draft, draft.row == row, isInSight(draft) {
            write(about: draft.items, setsAside: draft.setsAside)
            return true
        }
        guard case .finding(let id) = row, isOpen(row), let chosen = item(id) else { return use(row) }
        write(about: [chosen], setsAside: chosen.answer?.status == .setAside)
        return true
    }

    func item(_ id: Finding.ID) -> FindingsReport.Item? {
        guard let check = id.field.check else { return nil }
        return found[check]?.first { $0.id == id }
    }

    /// What a heading in the list stands for. Nil when there is none.
    func heading(for check: Finding.Check) -> Heading? {
        for section in sections {
            for case .heading(let heading) in section.rows where heading.check == check { return heading }
        }
        return nil
    }

    /// Goes to the checks that did not look, or not at every table.
    func showUnchecked() {
        setOpen(.unchecked, true)
        selection = .unchecked
    }

    /// The line that a row stands under. Nil for one at the edge.
    func heading(of row: RowID) -> RowID? {
        switch row {
        case .finding(let id): id.field.check.map(RowID.check).flatMap { shownRows.contains($0) ? $0 : nil }
        case .rest(let check): .check(check)
        case .query: .queries
        case .unread, .allUnread: .unreadTables
        case .unchecked, .notForEngine, .check, .lost, .queries, .sized, .unreadTables, .toCheck, .allToCheck: nil
        }
    }

    /// Goes to an insight of the recent queries. False when it is gone.
    func show(query place: String) -> Bool {
        guard queries?.insights.contains(where: { $0.place == place }) == true else { return false }
        (filter, search) = (.open, "")
        setOpen(.queries, true)
        selection = .query(place)
        return true
    }

    /// Goes to a finding, wherever it stands by now. False when it is gone.
    func show(finding id: Finding.ID) -> Bool {
        guard let item = report?.items.first(where: { $0.id == id }) else { return false }
        (filter, search) = (Filter(item), "")
        whole.insert(item.finding.check)
        setOpen(.check(item.finding.check), true)
        setOpen(.finding(id), true)
        selection = .finding(id)
        return true
    }

    /// The open findings about one table, also before they are read.
    func show(table: SchemaObjectKey) {
        searchedTable = table.qualifiedName
        (filter, search) = (.open, table.qualifiedName)
        closedInSearch = []
        arrange()
    }

    // MARK: Sizes

    /// The tables that the part about sizes lists by their size.
    func sized(in report: FindingsReport) -> [TableSizes.Row] {
        guard let sizes = report.sizes else { return [] }
        return showsGrown && !report.isOneReading ? sizes.grown : sizes.largest
    }

    /// The tables that nothing reads, as far as they are listed.
    func unread(in report: FindingsReport) -> ArraySlice<TableSizes.Unread> {
        guard let all = report.sizes?.unread, isOpen(.unreadTables) else { return [] }
        return showsAllUnread ? all[...] : all.prefix(Self.firstRows)
    }

    /// The table that a row about sizes opens. Nil for any other row, and for a
    /// table that the schema does not list.
    func table(of row: RowID) -> SchemaObjectKey? {
        switch row {
        case .sized(let table), .unread(let table): report?.sizes?.notInSchema.contains(table) == false ? table : nil
        case .unchecked, .notForEngine, .check, .finding, .rest, .lost, .queries, .query, .unreadTables, .allUnread, .toCheck, .allToCheck: nil
        }
    }

    private func isListed(_ row: RowID) -> Bool {
        guard filter == .open, !isSearching, let report, let sizes = report.sizes else { return false }
        return switch row {
        case .sized(let table): sized(in: report).contains { $0.table == table }
        case .unreadTables: !sizes.unread.isEmpty
        case .unread(let table): unread(in: report).contains { $0.table == table }
        case .allUnread: isOpen(.unreadTables) && unread(in: report).count < sizes.unread.count
        case .unchecked, .notForEngine, .check, .finding, .rest, .lost, .queries, .query, .toCheck, .allToCheck: false
        }
    }

    // MARK: Arranging

    /// What is the same for every filter and search. There can be tens of
    /// thousands of findings, and `arrange` runs with each letter typed.
    private func sortOut() {
        let items = report?.items ?? [], lost = report?.noLongerFound ?? []
        found = Dictionary(grouping: items, by: \.finding.check)
        openFindings = items.filter { $0.state == .open }.map(\.finding)
        counts = items.reduce(into: [.noLongerFound: lost.count]) { $0[Filter($1), default: 0] += 1 }
        let relationships = report?.relationships
        // A finding with a text has its own way back.
        let beside = Set(items.compactMap { item in item.decision == nil ? nil : RelationshipSubject(item.finding) })
        allDecided = [
            .open: Decided.all(relationships?.unsettled ?? []),
            .answered: Decided.all((relationships?.standing ?? []).filter { !beside.contains($0.subject) }),
        ]
        counts[.answered, default: 0] += allDecided[.answered]?.count ?? 0
        hasSeveralSchemas = items.contains { $0.finding.table.database != items[0].finding.table.database }
        let candidates = lost.compactMap { entry, candidate in candidate.map { ($0.id, entry) } }
        offers = Dictionary(candidates) { first, _ in first }
    }

    private func arrange() {
        sections = Finding.Group.allCases.compactMap { group in
            let shown = group.checks.flatMap { rows(of: $0, in: group, found[$0] ?? []) }
            return shown.isEmpty ? nil : Section(group: group, rows: shown)
        }
        lost = (report?.noLongerFound ?? []).filter { isWanted([$0.entry.place.object.qualifiedName]) }
            .map { Lost(entry: $0.entry, candidate: $0.candidate) }
        toCheck = listedToCheck
        decided = (allDecided[filter] ?? []).filter { isWanted([$0.entry.place.owner.qualifiedName]) }
        dropHiddenSelection()
        onArrange()
    }

    /// Whatever the search is for.
    private var allToCheck: [RowsToCheck.Item] {
        guard filter == .open, let all = report?.rowsToCheck.items, !all.isEmpty, canReadRows() else { return [] }
        return all
    }

    private var listedToCheck: [Row] {
        let all = allToCheck.filter { isWanted([$0.subject.table.qualifiedName]) }
        let listed = showsAllToCheck ? all[...] : all.prefix(Self.firstRows)
        let rest: [Row] = listed.count < all.count ? [.allToCheck(count: all.count)] : []
        return listed.map { .toCheck($0) } + rest
    }

    /// The keys would open and close a row that nobody sees.
    private func dropHiddenSelection() {
        let isShown = switch selection {
        case .check, .finding, .rest, .lost: selection.map(shownRows.contains) ?? true
        case .queries, .query: filter == .open && !isSearching && queries?.insights.isEmpty == false
        case .sized, .unreadTables, .unread, .allUnread: selection.map { isListed($0) } ?? true
        case .toCheck, .allToCheck: toCheck.contains { $0.id == selection }
        case .unchecked, .notForEngine, nil: true
        }
        if !isShown { selection = nil }
    }

    private func rows(of check: Finding.Check, in group: Finding.Group, _ all: [FindingsReport.Item]) -> [Row] {
        let items = all.filter { isShown($0) }
        guard let first = items.first else { return [] }
        // “1 of 4” keeps the line that says so, where nothing is urgent.
        if items.count == 1, group == .stopsWork || all.count == 1 { return [.finding(first, isAlone: true)] }
        let showsRows = isOpen(.check(check))
        let heading = Heading(
            check: check, count: items.count, total: all.count,
            withoutText: showsRows && filter == .open ? items.filter { $0.answer == nil && offers[$0.id] == nil } : []
        )
        guard showsRows else { return [.heading(heading)] }
        let listed = whole.contains(check) ? items[...] : items.prefix(Self.firstRows)
        let rest: [Row] = listed.count < items.count ? [.rest(check, count: items.count)] : []
        return [.heading(heading)] + listed.map { .finding($0, isAlone: false) } + rest
    }

    private func shown(_ check: Finding.Check) -> [FindingsReport.Item] {
        (found[check] ?? []).filter { isShown($0) }
    }

    private func isShown(_ item: FindingsReport.Item) -> Bool {
        Filter(item) == filter && (!isSearching || isWanted(item.finding.tableNames))
    }

    private func isWanted(_ tables: Set<String>) -> Bool {
        if let searchedTable { return tables.contains(searchedTable) }
        return !isSearching || tables.contains { $0.localizedCaseInsensitiveContains(wanted) }
    }
}
