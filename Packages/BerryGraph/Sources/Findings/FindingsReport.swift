import BerryDriverKit
import BerryStore
import Foundation

/// What a person who takes over a database should know: the findings with the
/// answers to them, and what nobody looked at.
public struct FindingsReport: Sendable {
    /// Where a finding stands for the people who work with the database.
    public enum State: Sendable, Equatable {
        case open, answered, setAside
    }

    public struct Item: Sendable, Identifiable {
        public let finding: Finding
        public let answer: FindingAnswer?
        /// When it was dismissed in an earlier version, which asked for no
        /// reason.
        public let dismissedBefore: Date?
        /// Under which IDs that is stored, to take it back.
        public let dismissedAs: Set<String>
        /// What a person decided about the relationship that was found.
        public let decision: RelationshipDecisions.Standing?

        public init(
            finding: Finding, answer: FindingAnswer? = nil, dismissedBefore: Date? = nil, dismissedAs: Set<String> = [],
            decision: RelationshipDecisions.Standing? = nil
        ) {
            self.finding = finding
            self.answer = answer
            self.decision = decision
            self.dismissedBefore = dismissedBefore
            self.dismissedAs = dismissedAs
        }

        public var id: Finding.ID { finding.id }

        /// An answer counts before a dismissal of an earlier version. One that
        /// nobody stands behind changes nothing. What was set aside is open
        /// again, with its reason, once its number has come a step closer to
        /// the limit, or the limit is another one.
        public var state: State {
            switch answer?.status {
            case .answered: .answered
            case .setAside: answer?.rise == nil ? .setAside : .open
            case .suggested, nil: dismissedBefore == nil ? .open : .setAside
            }
        }
    }

    /// A check that did not look, or not at every table, and why.
    public struct Unchecked: Sendable, Equatable, Identifiable {
        public let check: Finding.Check
        public let gaps: [FindingGap]

        public var id: Finding.Check { check }
    }

    /// A reading of the statistics that the server refused, after the one that
    /// the numbers are of.
    public struct StatisticsFailure: Sendable, Equatable {
        public let at: Date
        /// Each once. Empty where the server gave none.
        public let reasons: [Evidence.Reason]

        public init(at: Date, reasons: [Evidence.Reason]) {
            self.at = at
            self.reasons = reasons
        }
    }

    /// What was looked at and what was not, without the findings and without
    /// what people wrote about them.
    public struct Coverage: Sendable, Equatable {
        /// These are as in `FindingsReport`.
        public let ran: [Finding.Check], pending: [Finding.Check]
        public let seesEverything: Bool?
        public let schemas: [String]?
        public let schemaReadAt: Date, statisticsReadAt: Date?
        public let statisticsFailure: StatisticsFailure?
        public let isOneReading: Bool
        public let notForEngine: [Finding.Check], notAskedFor: [Finding.Check]
        /// In the order of the screen, without those of `notForEngine`.
        public let unchecked: [Unchecked]

        /// How many checks this kind of database can have, without those of
        /// `notAskedFor`.
        public var possible: Int { Finding.Check.Known.allCases.count - notForEngine.count - notAskedFor.count }

        /// Whether one of them looks at the statistics of the server.
        public var needsStatistics: Bool {
            Finding.Check.Known.allCases.contains { $0.needsNumbers && !notForEngine.contains(Finding.Check($0)) }
        }

        init(_ report: FindingsReport) {
            ran = report.ran
            pending = report.pending
            seesEverything = report.seesEverything
            schemas = report.schemas
            schemaReadAt = report.schemaReadAt
            statisticsReadAt = report.statisticsReadAt
            statisticsFailure = report.statisticsFailure
            isOneReading = report.isOneReading
            let without = report.notForEngine, gaps = Dictionary(grouping: report.gaps, by: \.check)
            (notForEngine, notAskedFor) = (without, report.notAskedFor)
            unchecked = Finding.Group.allCases.flatMap(\.checks).filter { !without.contains($0) }
                .compactMap { check in gaps[check].map { Unchecked(check: check, gaps: $0) } }
        }
    }

    public var coverage: Coverage { Coverage(self) }

    /// The checks for what this kind of database does not have, in the order of
    /// the screen. No reading can let them run, so they are not counted with
    /// those that did not look.
    public var notForEngine: [Finding.Check] {
        let without = Set(gaps.filter { $0.reason == .engineHasNone && $0.tables == nil }.map(\.check))
        return Finding.Group.allCases.flatMap(\.checks).filter(without.contains)
    }

    /// In the order of the screen: by check, keys by how much of their numbers
    /// is used, tables without a key by size, and all others by name.
    public let items: [Item]
    /// Those that looked at the database, in the order of the screen. One that
    /// left out some tables is among them, with a gap for these.
    public let ran: [Finding.Check]
    /// Those that were put off. Each other one that is not in `ran` has a gap,
    /// unless it is in `notAskedFor` or there was nothing to look at.
    public let pending: [Finding.Check]
    /// By check, and at most one for each reason.
    public let gaps: [FindingGap]
    /// Answers whose finding is not there any more, though its check ran, with
    /// the finding that each may belong to now.
    public let noLongerFound: [(entry: SchemaAnnotation, candidate: Finding?)]
    /// How many likely relationships are not in `items`, because a person
    /// confirmed them, ruled them out, or confirmed another one of their column.
    /// Say it beside an empty list, which would look as if none was found.
    public let decided: Int
    /// What people decided about relationships, also about those that no check
    /// finds. Nil where no decision was read.
    public let relationships: DecidedRelationships?
    public let waiting: IndexesWaiting?
    /// Nil without any statistics.
    public let sizes: TableSizes?
    public let schemaReadAt: Date
    public let statisticsReadAt: Date?
    /// Nil also without any statistics: `gaps` has the reasons then.
    public let statisticsFailure: StatisticsFailure?
    /// Nil when nobody said it. A stored schema does not tell MariaDB from
    /// MySQL.
    public let engine: SchemaSnapshot.Engine?
    /// Whether no table or view was there to look at. The database can still
    /// have some that the account does not see. No check is in `ran` then.
    public let isWithoutTables: Bool
    /// Whether it is certain that the account sees every table and view. Nil
    /// for an engine that lists also what an account has no right to.
    public let seesEverything: Bool?
    /// Those that were read, where somebody chose them. Nil for all.
    public let schemas: [String]?
    /// Whether it is of a single reading that was not stored, so that nothing
    /// is known of the days before and nothing will be compared with it.
    public let isOneReading: Bool
    /// The checks of rows for which nobody had any rows counted, and that found
    /// nothing in a count for something else. That is no gap: rows are read only
    /// when a person asks for it.
    public internal(set) var notAskedFor: [Finding.Check] = []
    /// Empty also where the numbers of the rows could not be looked up.
    package var rowsToCheck = RowsToCheck()

    public init(
        items: [Item], ran: [Finding.Check], pending: [Finding.Check] = [], gaps: [FindingGap] = [],
        noLongerFound: [(entry: SchemaAnnotation, candidate: Finding?)] = [], decided: Int = 0,
        relationships: DecidedRelationships? = nil, waiting: IndexesWaiting? = nil, sizes: TableSizes? = nil,
        schemaReadAt: Date, statisticsReadAt: Date? = nil, statisticsFailure: StatisticsFailure? = nil,
        engine: SchemaSnapshot.Engine? = nil, isWithoutTables: Bool = false, seesEverything: Bool? = nil, schemas: [String]? = nil,
        isOneReading: Bool = false
    ) {
        self.items = items
        self.ran = ran
        self.pending = pending
        self.gaps = gaps
        self.noLongerFound = noLongerFound
        self.decided = decided
        self.relationships = relationships
        self.waiting = waiting
        self.sizes = sizes
        self.schemaReadAt = schemaReadAt
        self.statisticsReadAt = statisticsReadAt
        self.statisticsFailure = statisticsFailure
        self.engine = engine
        self.isWithoutTables = isWithoutTables
        self.seesEverything = seesEverything
        self.schemas = schemas
        self.isOneReading = isOneReading
    }

    /// From what is stored of a connection. It asks no server.
    ///
    /// - Parameters:
    ///   - place: the `ConnectionProfile.placeFingerprint(database:)` of the
    ///     connection as it was opened. Statistics of another one are left
    ///     out. Without it nothing is known of what the server counted, now or
    ///     in the days before.
    ///   - answers: the entries of the database. Names and descriptions among
    ///     them are left out.
    ///   - measurements: what was counted in the rows of the same database.
    ///     Without it the checks of the rows say that they did not look.
    ///   - dialect: writes the suggested statements; without one there are
    ///     none.
    /// - Throws: `RecordedSchemaReader.Refusal` when no schema is stored,
    ///   `CancellationError`, and an error of the store.
    public static func stored(
        _ store: BerryStore, profileID: UUID, driver: DriverID, place: String?, answers: [SchemaAnnotation],
        measurements: Measurements? = nil, dialect: (any SQLDialect)?
    ) throws -> FindingsReport {
        try CheckedSchema.stored(store, profileID: profileID, driver: driver, place: place, measurements: measurements, dialect: dialect)
            .report(answers: answers, dismissals: store.dismissedInsights(profileID: profileID))
    }

    /// From one reading that is not stored.
    ///
    /// - Parameters:
    ///   - watches: what earlier readings of the same database saw of its
    ///     indexes, as in `BerryStore.schemaIndexWatches`. One counts only
    ///     while the server has the same index, counting period and number of
    ///     uses. Without them only the date of a last use tells how long an
    ///     index had none, and not every server keeps that date.
    ///   - dismissals: when each finding was dismissed in an earlier version,
    ///     by its former ID, as in `BerryStore.dismissedInsights`.
    ///   - measurements: what was counted in the rows of the same database, as
    ///     `Measurements.all()` has it. Without it, as when it could not be
    ///     looked up, the checks of the rows say that they did not look.
    /// - Throws: `CancellationError` alone.
    public static func once(
        _ snapshot: SchemaSnapshot, _ statistics: StatsReading, watches: [SchemaIndexWatch] = [], answers: [SchemaAnnotation],
        dismissals: [String: Date] = [:], measurements: [TableRef: [Measurements.Kept]]? = nil, dialect: (any SQLDialect)?
    ) throws -> FindingsReport {
        try CheckedSchema.once(snapshot, statistics, watches: watches, measurements: measurements, dialect: dialect)
            .report(answers: answers, dismissals: dismissals)
    }
}
