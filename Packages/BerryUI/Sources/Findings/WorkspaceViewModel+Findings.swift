import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// What a report of findings is made from. It is another one whenever
/// `WorkspaceViewModel.findings` would give another report.
struct FindingsKey: Equatable, Sendable {
    /// What the checks look at.
    struct Checked: Equatable, Sendable {
        /// Nil where there is nothing to check.
        let profileID: UUID?
        /// The revision of the stored schema, nil when none is stored.
        let schema: Int?
        /// Rules that are read for the first time do not move that revision.
        let rules: Int
        let statisticsReadAt: Date?, statisticsFailedAt: Date?
        /// Of what was read of a production database, which is not stored.
        let production: Int
        /// Of what was counted in the rows, at which only few checks look.
        var measurements: Int

        /// Whether nothing else is another one.
        func differsAtMostInCounts(from other: Checked) -> Bool {
            var same = self
            same.measurements = other.measurements
            return same == other
        }
    }

    let checked: Checked
    let answers: Int
}

/// How many findings about each table are open, for the pages of the tables.
struct TableFindings: Sendable {
    let key: FindingsKey.Checked
    /// By the qualified name.
    private let counts: [String: Int]

    init(_ report: FindingsReport, key: FindingsKey.Checked) {
        self.key = key
        counts = report.items.reduce(into: [:]) { counts, item in
            guard item.state == .open else { return }
            for name in item.finding.tableNames { counts[name, default: 0] += 1 }
        }
    }

    /// Nil for none.
    func count(of table: SchemaObjectKey) -> Int? { counts[table.qualifiedName] }
}

extension Finding {
    /// The qualified names of the tables that it is about, each once. Those
    /// that refer to each other in a circle are all of them, though the
    /// finding stands at the first.
    var tableNames: Set<String> {
        guard case .referenceCycle(let all) = detail else { return [table.qualifiedName] }
        return Set(all.map { SchemaObjectKey(database: $0.database, name: $0.name, kind: "table").qualifiedName }).union([table.qualifiedName])
    }
}

/// The checks of one stored schema, which run off the main actor. The slow one
/// comes after the others.
struct FindingChecks {
    let key: FindingsKey.Checked
    private let first: Task<CheckedSchema, any Error>
    private var last: Task<CheckedSchema, any Error>?
    /// With the slow one, once it is there.
    var whole: CheckedSchema?

    init(key: FindingsKey.Checked, _ read: @escaping @Sendable () throws -> CheckedSchema) {
        self.key = key
        first = Task.detached(priority: .userInitiated) { try read() }
    }

    mutating func run(isWhole: Bool) -> Task<CheckedSchema, any Error> {
        guard isWhole else { return first }
        if let last { return last }
        let first = first
        let task = Task.detached(priority: .userInitiated) { try await first.value.withLikelyRelationships() }
        last = task
        return task
    }

    func cancel() {
        first.cancel()
        last?.cancel()
    }
}

extension WorkspaceViewModel {
    var findingsKey: FindingsKey {
        let isChecked = intelligenceEntitled && session != nil && !isSchemaReadOff
        return FindingsKey(
            checked: FindingsKey.Checked(
                profileID: isChecked ? schemaProfileID : nil, schema: schemaStatus.revision, rules: rulesRevision,
                statisticsReadAt: statisticsReadAt, statisticsFailedAt: statisticsFailedAt,
                production: isSchemaReadOff ? productionCheck.revision : 0, measurements: measurementsRevision
            ),
            answers: annotationsRevision
        )
    }

    /// The findings about the active profile's database, with the answers to
    /// them. They come from what is stored, and on production from what
    /// `checkOnce` read: the server is asked nothing. Nil where there is
    /// nothing to check: without a licence, and before either was read.
    ///
    /// The checks run off the main actor. While a graph view is open they run
    /// once for each state of the schema and its statistics, so an answer
    /// changes the report without another run, and what was counted in the rows
    /// lets only the checks of the rows run again.
    ///
    /// - Parameter isWhole: false for a report without the search for likely
    ///   relationships, which takes about as long as all other checks. It is
    ///   `pending` in it, unless it is there already.
    /// - Throws: `CancellationError`, and an error of the store.
    func findings(isWhole: Bool = true) async throws -> FindingsReport? {
        // Another window can have read the schema since.
        await reloadSchemaStatus()
        let key = findingsKey.checked
        guard let session, let store else { return nil }
        let checked: CheckedSchema, profileID: UUID
        if isSchemaReadOff {
            guard intelligenceEntitled, let id = session.profileID, let once = try await checkedOnce(of: session) else { return nil }
            (checked, profileID) = (once, id)
        } else {
            guard let id = key.profileID else { return nil }
            do {
                checked = try await checkedSchema(key, isWhole: isWhole, of: session, profileID: id, in: store)
            } catch is RecordedSchemaReader.Refusal {
                return nil
            }
            profileID = id
        }
        let report = try await self.report(on: checked, of: session, profileID: profileID, in: store)
        // The schema can have been read again meanwhile.
        await showKeptChecks(in: findingsKey.checked.differsAtMostInCounts(from: key) ? checked.snapshot : nil, of: session)
        var counts: TableFindings?
        // Without the slow check there would be fewer than the list shows.
        if report.pending.isEmpty { counts = try await offMainActor { TableFindings(report, key: key) } }
        // The window can show another connection by now, or one that was
        // marked as production meanwhile.
        let now = findingsKey.checked
        guard self.session?.id == session.id, now.profileID == key.profileID, now.production == key.production else { return nil }
        if let counts { tableFindings = counts }
        return report
    }

    /// Puts the answers that are kept on this Mac beside what was found.
    private func report(
        on checked: CheckedSchema, of session: Session, profileID: UUID, in store: BerryStore
    ) async throws -> FindingsReport {
        // The schema is that of the database that the connection opened, also
        // after a `USE`.
        let target = annotationTarget(in: session.openedIn.name)
        var names: SchemaAnnotations?
        if let target { names = await openAnnotations(target, exactly: false, readsCollation: false)?.names }
        return try await offMainActor { [names] in
            checked.report(answers: try names?.all() ?? [], dismissals: try store.dismissedInsights(profileID: profileID))
        }
    }

    // MARK: Production

    /// Whether a person can have the open connection checked once: one of a
    /// production database, which nothing else here reads.
    var canCheckOnce: Bool {
        guard intelligenceEntitled, schemaStatus.situation == .production, let session else { return false }
        return !session.hasPrivateDatabase && SchemaSnapshot.Engine(driver: session.config.driver) != nil
    }

    /// What the screen offers there. Nil where it is not for `checkOnce`.
    var productionOffer: ProductionOffer? {
        guard canCheckOnce, let session else { return nil }
        return ProductionOffer(check: productionCheck, driver: session.config.driver)
    }

    /// Reads the open production database once: its structure and what the
    /// server counts, on a connection of its own. Nothing is stored. What was
    /// found is held in `productionCheck` until the connection closes.
    ///
    /// - Throws: `SchemaSnapshotReader.TooMany` when schemas have to be chosen
    ///   first, `CancellationError` when it was stopped or cannot be done here,
    ///   and an error of the server.
    @discardableResult
    func checkOnce() async throws -> FindingsReport {
        try Task.checkCancellation()
        guard canCheckOnce, let session, let store, let profileID = session.profileID else { throw CancellationError() }
        let check = productionCheck, dialect = session.dialect
        let (number, schemas) = try check.begin()
        do {
            let read = try await LiveReading.read(session, schemas: schemas, most: SchemaSnapshotReader.mostUnasked) { step in
                Task { @MainActor in check.note(step, of: number) }
            }
            let measurements = self.measurements(in: session.openedIn.name), counts = measurementsRevision
            let checked = try await offMainActor {
                try CheckedSchema.once(read.snapshot, read.statistics, measurements: measurements?.all(), dialect: dialect)
            }
            try Task.checkCancellation()
            guard self.session?.id == session.id, check.keep(checked, of: session.id, number: number, counts: counts) else { throw CancellationError() }
            return try await self.report(on: checked, of: session, profileID: profileID, in: store)
        } catch {
            check.end(number, with: error)
            throw error
        }
    }

    /// What `checkOnce` read, with what was counted in the rows since. Those
    /// numbers are in the store, so the server is asked nothing.
    private func checkedOnce(of session: Session) async throws -> CheckedSchema? {
        let check = productionCheck, counts = measurementsRevision, revision = check.revision
        guard let once = check.checked(of: session.id), check.counts != counts else { return check.checked(of: session.id) }
        let measurements = self.measurements(in: session.openedIn.name)
        let counted = try await offMainActor { try once.withMeasurements(measurements?.all()) }
        check.recount(counted, of: revision, counts: counts)
        return counted
    }

    // MARK: The page of a table

    /// How many findings about a table are open. Nil for none, and where
    /// nothing was checked. What was known before stays while the checks run
    /// on a newer state of the same database.
    func openFindings(about object: SchemaObject) -> Int? {
        let now = findingsKey.checked
        guard canHaveHistory(object), let known = tableFindings, known.key.profileID == now.profileID, known.key.production == now.production
        else { return nil }
        return known.count(of: SchemaObjectKey(object))
    }

    /// Finds out what `openFindings` says, unless it is known for the state of
    /// the database that is stored now. It asks no server.
    func countFindings(about object: SchemaObject) async {
        guard canHaveHistory(object), tableFindings?.key != findingsKey.checked else { return }
        // Without an answer the page has no line about findings.
        _ = try? await findings()
    }

    /// Opens the list of findings with the open ones about one table.
    func showFindings(about object: SchemaObject) {
        findingsModel.show(table: SchemaObjectKey(object))
        bringToFront(.insights)
    }

    // MARK: Answers

    /// What the screen does with the texts that a person writes.
    var findingAnswerWork: FindingAnswerEditor.Work {
        var work = decidingWork { try $0.answerTarget() }
        work.save = { [weak self] draft in
            guard let self else { throw AnnotationScreenText.NotKept.connection }
            return try await self.answer(
                draft.items, draft.text, setsAside: draft.setsAside, former: draft.seen?.value, formerState: draft.seen?.state
            )
        }
        work.reopen = { [weak self] item in
            guard let self else { throw AnnotationScreenText.NotKept.connection }
            return try await self.reopen(item)
        }
        work.move = { [weak self] entry, finding in
            guard let self else { throw AnnotationScreenText.NotKept.connection }
            return try await self.changeAnswers { try $0.move(entry.place, to: finding.place, only: [entry]) }
        }
        work.delete = { [weak self] entry in
            guard let self else { throw AnnotationScreenText.NotKept.connection }
            return try await self.changeAnswers { try $0.remove([entry]) }
        }
        return work
    }

    /// Writes one text beside each of `items`, at once or not at all: the
    /// answer to what was found, or why nothing needs to be done.
    ///
    /// - Parameters:
    ///   - items: of one check. What an answer is given for is kept by place,
    ///     and two checks can find something at one place.
    ///   - former: the text that the person saw there, nil for none. One that
    ///     was changed since then is not overwritten.
    ///   - formerState: what that text was meant as, nil when it does not
    ///     matter.
    /// - Returns: those that were changed meanwhile, and what undoes the rest.
    @discardableResult
    func answer(
        _ items: [FindingsReport.Item], _ text: String, setsAside: Bool, former: String?, formerState: SchemaAnnotation.State? = nil
    ) async throws -> FindingAnswerEditor.Saved {
        // An empty text would remove the one that is there.
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AnnotationScreenText.NotKept.empty }
        let target = try answerTarget()
        let change = try await offMainActor {
            var seen: [SchemaAnnotation.Place: AnnotationFacts] = [:]
            let edits = items.map { item in
                let edit = item.edit(to: text, from: former, formerState, state: setsAside ? .dismissed : .confirmed)
                seen[edit.place] = AnnotationFacts(item.finding)
                return edit
            }
            return (edits: edits, seen: seen)
        }
        return try await confirmAnnotations(change.edits, seen: change.seen, target)
    }

    /// The finding is open again, without the text that a person wrote and
    /// without the dismissal of an earlier version.
    ///
    /// - Returns: the text that was changed since the person saw it. It stays,
    ///   and the finding with it.
    func reopen(_ item: FindingsReport.Item) async throws -> [AnnotationMerge.Conflict] {
        let store = store, profileID = schemaProfileID
        if let entry = item.answer?.entry {
            let removal = item.edit(to: "", from: entry.value, entry.state, state: .confirmed)
            let conflicts = try await confirmAnnotations([removal], seen: [:], answerTarget()).conflicts
            guard conflicts.isEmpty else { return conflicts }
        }
        if !item.dismissedAs.isEmpty, let store, let profileID {
            try await offMainActor { try store.deleteRecommendationFeedback(profileID: profileID, insightIDs: item.dismissedAs) }
            noteAnnotationsChanged()
        }
        return []
    }

    /// Of the database that the findings are about, see `findings`.
    func answerTarget() throws -> AnnotationTarget {
        guard let session, let target = annotationTarget(in: session.openedIn.name) else { throw AnnotationScreenText.NotKept.connection }
        return target
    }

    /// Returns how many texts stay as they are.
    private func changeAnswers(_ change: @escaping @Sendable (SchemaAnnotations) throws -> Int) async throws -> Int {
        guard let staying = try await changeAnnotations(of: answerTarget(), change) else { throw AnnotationScreenText.NotKept.connection }
        return staying
    }

    // MARK: Checks

    private func checkedSchema(
        _ key: FindingsKey.Checked, isWhole: Bool, of session: Session, profileID: UUID, in store: BerryStore
    ) async throws -> CheckedSchema {
        let known = findingChecks.flatMap { $0.key == key ? $0 : nil }
        if let whole = known?.whole { return whole }
        var checks = known ?? recounted(for: key, of: session) ?? newChecks(key, of: session, profileID: profileID, in: store)
        let task = checks.run(isWhole: isWhole)
        // As with the graphs: what a large schema gives is not held for the
        // whole session.
        let isKept = graphViewers > 0
        if isKept { findingChecks = checks }
        do {
            let checked = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { [checks] in
                // Another caller can wait for those that are kept.
                if !isKept { checks.cancel() }
            }
            try Task.checkCancellation()
            if isWhole, findingChecks?.key == key { findingChecks?.whole = checked }
            return checked
        } catch {
            // One that failed is not kept, so the next call tries again.
            if task.isCancelled || !(error is CancellationError), findingChecks?.key == key { findingChecks = nil }
            throw error
        }
    }

    /// The checks that are kept, with what was counted in the rows since. Nil
    /// where anything else has changed, and while they still run.
    private func recounted(for key: FindingsKey.Checked, of session: Session) -> FindingChecks? {
        guard let kept = findingChecks, let whole = kept.whole, kept.key.differsAtMostInCounts(from: key) else { return nil }
        let measurements = self.measurements(in: session.openedIn.name)
        return FindingChecks(key: key) { try whole.withMeasurements(measurements?.all()) }
    }

    private func newChecks(
        _ key: FindingsKey.Checked, of session: Session, profileID: UUID, in store: BerryStore
    ) -> FindingChecks {
        findingRuns += 1
        let driver = session.config.driver, dialect = session.dialect, place = graphPlace
        let measurements = self.measurements(in: session.openedIn.name)
        return FindingChecks(key: key) {
            try CheckedSchema.stored(
                store, profileID: profileID, driver: driver, place: place, measurements: measurements, dialect: dialect, isWhole: false
            )
        }
    }

    /// What the plans of the recent statements show, without what was
    /// dismissed. A plain EXPLAIN is sent for each of them, and only when
    /// `PlanProbePolicy` allows it.
    ///
    /// A plan names its tables without their schema, so these are not among
    /// the findings, which stay with one table.
    func recentQueryInsights() async -> InsightsReport {
        guard intelligenceEntitled, let session else { return .notLooked(nil) }
        if case let .skip(reason) = probeDecision(for: session) { return .notLooked(reason) }
        let workload: [String]
        do {
            let history = try session.profileID.flatMap { try store?.history(for: .profile($0), in: workloadDatabase) }
            workload = (history ?? []).filter { $0.status == "success" }.map(\.sql)
        } catch {
            return InsightsReport(insights: [], workloadSkipped: nil, queries: 0, queriesRead: 0, historyFailure: FindingsText.failure(error))
        }
        let harvest = await PlanHarvester.analyze(
            statements: workload, session: session, through: planRouter
        ) { [weak self] in
            // A workspace that is gone cannot say what its connection holds; a
            // transient reason stores no partial digest.
            await self?.probeDecision(for: session) ?? .skip(.sessionHoldsHiddenState)
        }
        // They are about the tables of a connection that is gone.
        guard self.session?.id == session.id else { return .notLooked(.sessionHoldsHiddenState) }
        let dismissed = activeProfileID.flatMap { try? store?.dismissedInsightIDs(profileID: $0) } ?? []
        let shown = InsightsReport.ordered(withoutDismissed(harvest.insights, dismissed))
        return InsightsReport(
            insights: shown, workloadSkipped: harvest.skipped, queries: harvest.queries, queriesRead: harvest.queriesRead
        )
    }

    func withoutDismissed(_ insights: [Insight], _ dismissed: Set<String>) -> [Insight] {
        insights.filter { !dismissed.contains(feedbackID(of: $0.id)) }
    }
}

private extension InsightsReport {
    static func notLooked(_ reason: ProbeSkipReason?) -> Self {
        InsightsReport(insights: [], workloadSkipped: reason, queries: 0, queriesRead: 0)
    }
}

extension FindingsReport.Item {
    /// An answer can stand at another place than its finding, see
    /// `FindingAnswer.entry`.
    fileprivate func edit(
        to text: String, from former: String?, _ formerState: SchemaAnnotation.State?, state: SchemaAnnotation.State
    ) -> SchemaAnnotations.Edit {
        SchemaAnnotations.Edit(
            place: answer?.entry.place ?? finding.place, field: .finding(finding.check), value: text, former: former, state: state,
            formerState: formerState
        )
    }
}
