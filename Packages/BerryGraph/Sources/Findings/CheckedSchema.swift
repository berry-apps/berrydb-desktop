import BerryDriverKit
import BerryStore
import Foundation

/// What the checks found in one reading of a database, without the answers of
/// people. It is kept while they answer, so that an answer does not make the
/// checks run again.
package struct CheckedSchema: Sendable {
    package let snapshot: SchemaSnapshot
    private let dialect: (any SQLDialect)?
    private var found: [Finding]
    private var gaps: [FindingGap]
    private var pending: Set<Finding.Check>
    private let waiting: IndexesWaiting?
    private let sizes: TableSizes?
    private let statisticsReadAt: Date?
    private let statisticsFailure: FindingsReport.StatisticsFailure?
    private var isOneReading = false
    /// How many tables a check can look at, and at how many those that need
    /// numbers or rows could not.
    private let tables: Int
    private var extents: [Finding.Check.Known: StatisticsResult.Extent]
    /// Without what was found, since that changes with a decision.
    private var rowChecks: RowChecks
    private var countedRows: RowChecks.Result?

    /// It compares the names of all tables, which takes about as long as all
    /// the other checks.
    private static let slow = Finding.Check.Known.likelyRelationship

    /// - Parameters:
    ///   - rows: the statistics of one reading.
    ///   - gaps: what that reading could not read, or nil when it did not say.
    ///   - failure: a later reading that gave no rows.
    ///   - measurements: what was counted in the rows, as `Measurements.all()`
    ///     has it. Nil when it could not be looked up.
    ///   - isWhole: false to put off the search for likely relationships, which
    ///     `withLikelyRelationships()` adds.
    /// - Throws: `CancellationError` alone.
    init(
        _ snapshot: SchemaSnapshot, rows: [SchemaStatsRecord], gaps: [FindingGap]?, failure: (at: Date, gaps: [FindingGap])? = nil,
        watches: [SchemaIndexWatch] = [], spans: [SchemaStatsSpan] = [], measurements: [TableRef: [Measurements.Kept]]? = nil,
        dialect: (any SQLDialect)?, isWhole: Bool = true
    ) throws {
        let objects = snapshot.objects.map(\.key)
        // A version that did not ask for `health` left the gaps of the reading
        // before beside its own rows, so they say nothing about these.
        let isRead = gaps != nil && rows.contains { $0.health != nil }
        let refused = isRead ? gaps ?? [] : rows.isEmpty ? gaps ?? failure?.gaps ?? [] : []
        let statistics = isRead ? Self.statistics(rows, watches, of: objects) : [:]
        var checks = Set(Finding.Check.Known.allCases)
        if !isWhole { checks.remove(Self.slow) }
        let structure = try CatalogChecks.run(on: snapshot, dialect: dialect, checks: checks)
        let numbers = try StatisticsChecks.run(
            on: snapshot, statistics, readAt: rows.first?.updatedAt ?? snapshot.readAt, dialect: dialect
        )
        var all = structure.gaps + numbers.gaps + refused
        if !isRead {
            all += Finding.Check.Known.allCases.filter(\.needsNumbers).map { FindingGap(check: .init($0), reason: .notGiven) }
        }
        let estimates = rows.compactMap { row in row.rows.map { (ObjectKey(database: row.database, name: row.name), $0) } }
        rowChecks = try RowChecks(snapshot, measurements, tableRows: Dictionary(estimates, uniquingKeysWith: { first, _ in first }))
        try Task.checkCancellation()

        self.snapshot = snapshot
        self.dialect = dialect
        self.gaps = Self.joined(all)
        pending = isWhole ? [] : [Finding.Check(Self.slow)]
        waiting = numbers.waiting
        let partitioned = snapshot.engine != .postgres ? [] : snapshot.objects.filter {
            $0.rules?.options?.contains(where: SchemaScriptItems.isPartitioning) == true
        }.map(\.key)
        sizes = rows.isEmpty ? nil : TableSizes(spans, statistics: rows, objects: objects, partitioned: Set(partitioned), now: Date())
        statisticsReadAt = rows.first?.updatedAt
        if let failure, !rows.isEmpty {
            var reasons: [Evidence.Reason] = []
            // That the server gave nothing is what the failure says already.
            for gap in failure.gaps where gap.reason != .notGiven && !reasons.contains(gap.reason) { reasons.append(gap.reason) }
            statisticsFailure = FindingsReport.StatisticsFailure(at: failure.at, reasons: reasons)
        } else {
            statisticsFailure = nil
        }
        tables = Set(objects.filter { $0.kind == SchemaObjectKind.table.rawValue }).count
        extents = numbers.extents
        found = Self.inOrder(structure.found + numbers.found, rows)
    }

    /// From what is stored of a connection, see `FindingsReport.stored`.
    package static func stored(
        _ store: BerryStore, profileID: UUID, driver: DriverID, place: String?, measurements: Measurements?, dialect: (any SQLDialect)?,
        isWhole: Bool = true
    ) throws -> CheckedSchema {
        let snapshot = try RecordedSchemaReader(store: store).latest(profileID: profileID, driver: driver)
        let statistics = try place.map { try store.lastStatistics(profileID: profileID, place: $0) }
        let failure = try place.flatMap { try store.statisticsFailure(profileID: profileID, place: $0) }
        let watches = try place.map { try store.schemaIndexWatches(profileID: profileID, place: $0) } ?? []
        let spans = try place.map { try store.schemaStatsSpans(profileID: profileID, place: $0) } ?? []
        let counted = try measurements?.all()
        try Task.checkCancellation()
        return try CheckedSchema(
            snapshot, rows: statistics?.rows ?? [], gaps: FindingGap.read(statistics?.gaps),
            failure: failure.map { (at: $0.at, gaps: FindingGap.read($0.gaps) ?? []) }, watches: watches, spans: spans,
            measurements: counted, dialect: dialect, isWhole: isWhole
        )
    }

    /// From one reading that is not stored, see `FindingsReport.once`.
    /// Throws `CancellationError` alone.
    package static func once(
        _ snapshot: SchemaSnapshot, _ statistics: StatsReading, watches: [SchemaIndexWatch] = [],
        measurements: [TableRef: [Measurements.Kept]]? = nil, dialect: (any SQLDialect)?
    ) throws -> CheckedSchema {
        var checked = try CheckedSchema(
            snapshot, rows: statistics.rows, gaps: statistics.gaps, watches: watches, measurements: measurements, dialect: dialect
        )
        checked.isOneReading = true
        return checked
    }

    /// With the check that was put off.
    /// Throws `CancellationError` alone.
    package func withLikelyRelationships() throws -> CheckedSchema {
        guard !pending.isEmpty else { return self }
        let late = try CatalogChecks.run(on: snapshot, dialect: dialect, checks: [Self.slow])
        var whole = self
        whole.found = Self.inOrder(found + late.found)
        whole.gaps = Self.joined(gaps + late.gaps)
        whole.pending = []
        return whole
    }

    /// With what was counted in the rows since. All that the other checks found
    /// stays, since they look at no row, and so does the order of
    /// `FindingsReport.rowsToCheck`.
    ///
    /// - Parameter numbers: as `measurements` of `init`.
    /// - Throws: `CancellationError` alone.
    package func withMeasurements(_ numbers: [TableRef: [Measurements.Kept]]?) throws -> CheckedSchema {
        var counted = self
        counted.rowChecks = try RowChecks(snapshot, numbers, after: rowChecks)
        return counted
    }

    /// Puts the answers beside the findings. A likely relationship that a
    /// person decided is no finding any more, unless somebody wrote a text
    /// about it, which stays in sight.
    ///
    /// - Parameter dismissals: when each finding was dismissed in an earlier
    ///   version, by its former ID.
    package func report(answers: [SchemaAnnotation], dismissals: [String: Date] = [:]) -> FindingsReport {
        let known = FindingAnswers(answers, engine: snapshot.engine, collation: snapshot.facts?.collation)
        let decisions = RelationshipDecisions(answers, engine: snapshot.engine, collation: snapshot.facts?.collation)
        let relationships = DecidedRelationships(decisions, in: snapshot)
        return withRows(relationships).report(known, relationships, dismissals)
    }

    /// With what the rows show once the decisions of `decided` count.
    private func withRows(_ decided: DecidedRelationships) -> CheckedSchema {
        let rows = rowChecks.run(decided, in: snapshot)
        var whole = self
        whole.found = Self.inOrder(found.map(rowChecks.withCount) + rows.found)
        whole.gaps = Self.joined(gaps + rows.gaps)
        whole.extents.merge(rows.extents) { $1 }
        whole.countedRows = rows
        return whole
    }

    private func report(
        _ known: FindingAnswers, _ relationships: DecidedRelationships, _ dismissals: [String: Date]
    ) -> FindingsReport {
        let decisions = relationships.decisions
        let open = Set(CatalogChecks.withoutDecided(found, decisions, in: snapshot).open.map(\.id))
        let sharers = sharers(of: dismissals)
        let items = found.compactMap { finding -> FindingsReport.Item? in
            var decision: RelationshipDecisions.Standing?
            if !open.contains(finding.id) {
                guard let status = known.answer(to: finding)?.status, status != .suggested else { return nil }
                decision = RelationshipSubject(finding).flatMap { decisions.standing($0) }
            }
            let ids = dismissals.isEmpty ? [] : finding.formerIDs.enumerated().filter { place, id in
                dismissals[id] != nil && (place == 0 || sharers[id] == 1)
            }.map { $0.element }
            return FindingsReport.Item(
                finding: finding, answer: known.answer(to: finding), dismissedBefore: ids.compactMap { dismissals[$0] }.max(),
                dismissedAs: Set(ids), decision: decision
            )
        }
        let ran = Finding.Check.Known.allCases.map { Finding.Check($0) }.filter(hasLooked)
        var report = FindingsReport(
            items: items, ran: ran, pending: Array(pending), gaps: gaps, noLongerFound: withoutFinding(known, ran: ran),
            decided: found.count - items.count, relationships: relationships,
            waiting: waiting, sizes: sizes, schemaReadAt: snapshot.readAt, statisticsReadAt: statisticsReadAt,
            statisticsFailure: statisticsFailure, engine: snapshot.engine, isWithoutTables: snapshot.objects.isEmpty,
            seesEverything: snapshot.seesEverything, schemas: chosenSchemas,
            isOneReading: isOneReading
        )
        report.rowsToCheck = countedRows?.toCheck ?? RowsToCheck()
        report.notAskedFor = notAskedFor
        return report
    }

    /// An ID without the schema counts only while one thing has it. With tables
    /// of one name in two schemas nothing says which was meant. For the table
    /// `shop.logs` it is also the ID, with the schema, that `logs` in the schema
    /// `shop` has.
    ///
    /// Only the IDs in `dismissals` are counted: this runs with each answer, and
    /// a schema can have tens of thousands of indexes.
    private func sharers(of dismissals: [String: Date]) -> [String: Int] {
        guard !dismissals.isEmpty else { return [:] }
        var sharers: [String: Int] = [:]
        func count(_ ids: [String]) {
            for id in ids where dismissals[id] != nil { sharers[id, default: 0] += 1 }
        }
        for finding in found where finding.check != .indexIdle { count(finding.formerIDs) }
        guard dismissals.keys.contains(where: { $0.hasPrefix(StatisticsChecks.formerIndexRule + ".") }) else { return sharers }
        // A stored dismissal can be about an index that is still watched, which
        // has no finding yet.
        for object in snapshot.objects {
            for index in object.rules?.indexes ?? [] {
                count(StatisticsChecks.formerIDs(ofIndex: index.name, in: object.key.database))
            }
        }
        return sharers
    }

    // MARK: What was looked at

    /// Nil also for the one database that a connection to MySQL or MariaDB
    /// opens, which nobody chose.
    private var chosenSchemas: [String]? {
        guard let schemas = snapshot.limitedTo else { return nil }
        let isOwn = snapshot.engine.schemaIsDatabase && schemas.count == 1 && schemas.first == snapshot.facts?.database
        return isOwn ? nil : schemas.sorted()
    }

    private var notAskedFor: [Finding.Check] { countedRows?.notAskedFor.map { Finding.Check($0) } ?? [] }

    /// Whether a check looked at any table or view.
    private func hasLooked(_ check: Finding.Check) -> Bool {
        guard !snapshot.objects.isEmpty, !notAskedFor.contains(check) else { return false }
        let own = gaps.filter { $0.check == check }
        guard !pending.contains(check), !own.contains(where: { $0.tables == nil }) else { return false }
        if own.isEmpty || found.contains(where: { $0.check == check }) { return true }
        // The gaps of a check of numbers can count one table for several
        // reasons, and one of rows looks only at some tables.
        if let known = check.known, known.needsNumbers || known.needsRows { return extents[known].map { $0.left < $0.tables } ?? false }
        return own.reduce(0) { $0 + ($1.tables ?? 0) } < tables
    }

    /// Answers without their finding, of checks that would have found it. The
    /// snapshot knows which tables the server refused, and nothing knows which
    /// others a check left out.
    ///
    /// A check of the rows knows it by the place, also where it is not in `ran`:
    /// one relationship was counted, and nobody asked for the other columns.
    private func withoutFinding(
        _ answers: FindingAnswers, ran: [Finding.Check]
    ) -> [(entry: SchemaAnnotation, candidate: Finding?)] {
        let ofRows = Finding.Check.Known.allCases.filter(\.needsRows).map { Finding.Check($0) }
        let unsure = Set(gaps.filter { gap in
            // Only where no number could be looked up nothing is known of any
            // place.
            if gap.check.known?.needsRows == true { return gap.tables == nil }
            if case .failed = gap.reason { return gap.check.known?.needsNumbers == true }
            return true
        }.map(\.check))
        let lost = answers.withoutFinding(among: found, ran: Set(ran + ofRows).subtracting(unsure), in: snapshot)
            .filter { countedRows?.isUnsure(of: $0.entry) != true }
        guard waiting != nil, lost.contains(where: { $0.entry.field.check == .indexIdle }) else { return lost }
        // The server can have begun to count anew. An index is then watched
        // again, and nobody knows yet whether something uses it.
        var schema = AnnotatedSchema(snapshot)
        return lost.filter { entry, _ in
            guard entry.field.check == .indexIdle, case .here = schema.find(entry.place) else { return true }
            return false
        }
    }

    // MARK: Putting together

    /// The numbers by the objects of the schema. They do not tell a
    /// materialized view from a table.
    private static func statistics(
        _ rows: [SchemaStatsRecord], _ watches: [SchemaIndexWatch], of objects: [SchemaObjectKey]
    ) -> [SchemaObjectKey: TableStatistics] {
        let known = Dictionary(
            objects.map { (ObjectKey(database: $0.database, name: $0.name), $0) }, uniquingKeysWith: { first, _ in first }
        )
        let watched = Dictionary(grouping: watches) { ObjectKey(database: $0.database, name: $0.table) }
        let decoder = JSONDecoder()
        return Dictionary(
            rows.map { row -> (SchemaObjectKey, TableStatistics) in
                let name = ObjectKey(database: row.database, name: row.name)
                let key = known[name]
                    ?? SchemaObjectKey(database: row.database, name: row.name, kind: SchemaObjectKind.table.rawValue)
                let uses = IndexUse.uses(GraphReader.indexCounters(of: row.indexStats, decoder: decoder), watched[name] ?? [])
                return (key, TableStatistics(record: row, indexes: uses))
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// By check, each as the checks ordered it. A table without a key matters
    /// the more the larger it is.
    private static func inOrder(_ found: [Finding], _ rows: [SchemaStatsRecord] = []) -> [Finding] {
        var ofCheck = Dictionary(grouping: found, by: \.check)
        if !rows.isEmpty, let without = ofCheck[.noPrimaryKey] {
            let sizes = Dictionary(
                rows.map { (ObjectKey(database: $0.database, name: $0.name), $0.sizeBytes) }, uniquingKeysWith: { first, _ in first }
            )
            let sized = without.enumerated().map { place, finding in
                let table = ObjectKey(database: finding.table.database, name: finding.table.name)
                return (place: place, bytes: (sizes[table] ?? nil) ?? -1, finding: finding)
            }
            ofCheck[.noPrimaryKey] = sized.sorted { ($1.bytes, $0.place) < ($0.bytes, $1.place) }.map { $0.finding }
        }
        return Finding.Check.Known.allCases.flatMap { ofCheck[Finding.Check($0)] ?? [] }
    }

    /// By check, and one for each reason. A gap for all tables leaves nothing
    /// for one for some of them, and a reason nothing for the bare fact that
    /// something was not read.
    private static func joined(_ gaps: [FindingGap]) -> [FindingGap] {
        let ofCheck = Dictionary(grouping: gaps, by: \.check)
        return Finding.Check.Known.allCases.flatMap { known -> [FindingGap] in
            let all = ofCheck[Finding.Check(known)] ?? []
            var ofAllTables = all.filter { $0.tables == nil }
            if ofAllTables.contains(where: { $0.reason != .notGiven }) { ofAllTables.removeAll { $0.reason == .notGiven } }
            var joined: [FindingGap] = []
            for gap in ofAllTables.isEmpty ? all : ofAllTables {
                guard let place = joined.firstIndex(where: { $0.reason == gap.reason }) else {
                    joined.append(gap)
                    continue
                }
                if let one = joined[place].tables, let other = gap.tables {
                    joined[place] = FindingGap(check: gap.check, reason: gap.reason, tables: one + other)
                }
            }
            return joined
        }
    }
}
