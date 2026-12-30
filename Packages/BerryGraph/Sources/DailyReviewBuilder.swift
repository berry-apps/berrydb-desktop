import BerryStore
import Foundation

/// What the assistant is told about the findings of a database. It holds
/// counts and titles, and nothing that a person wrote about them.
public struct DailyReviewSummary: Codable, Sendable, Equatable {
    /// Open findings about what can stop work, about what the database cannot
    /// answer, and about what could be tidied, each with the plans of that
    /// severity.
    public let criticalCount, warningCount, infoCount: Int
    /// Up to 5 titles, most severe first.
    public let topInsightTitles: [String]
    /// Why the recent statements were not planned, so the counts are of the
    /// findings alone. Optional, so digests stored before it existed still
    /// decode, with nil.
    public let workloadSkipped: ProbeSkipReason?
    /// The checks that say nothing, so that no count is taken for theirs. One
    /// that this kind of database has nothing for is not among them. Nil in a
    /// digest of a version whose counts meant something else.
    public let checksNotRun: [Finding.Check]?
    /// Those that left out some tables.
    public let checksRunInPart: [Finding.Check]?
    /// As in `FindingsReport`.
    public let seesEverything: Bool?
    public let schemas: [String]?

    public init(
        criticalCount: Int, warningCount: Int, infoCount: Int, topInsightTitles: [String],
        workloadSkipped: ProbeSkipReason? = nil, checksNotRun: [Finding.Check]? = nil, checksRunInPart: [Finding.Check]? = nil,
        seesEverything: Bool? = nil, schemas: [String]? = nil
    ) {
        self.criticalCount = criticalCount
        self.warningCount = warningCount
        self.infoCount = infoCount
        self.topInsightTitles = topInsightTitles
        self.workloadSkipped = workloadSkipped
        self.checksNotRun = checksNotRun
        self.checksRunInPart = checksRunInPart
        self.seesEverything = seesEverything
        self.schemas = schemas
    }
}

/// Why there is no digest. The assistant is given the raw values.
public enum DailyReviewAbsence: String, Sendable {
    case production
    /// There is no stored schema of this database that could be read.
    case schemaNotRead = "schema_not_read"
    /// Reading the schema would not help: the connection is not saved, shows
    /// another database than its own, or cannot be checked.
    case notForThisConnection = "not_for_this_connection"
    /// What the digest counts is being read.
    case beingRead = "schema_being_read"
    /// Three zeros would read as a database in which nothing was found.
    case noTables = "no_tables"
    /// For a reason that passes, see `ProbeSkipReason.isTransient`.
    case plansNotPossible = "plans_not_possible_now"
}

/// Builds a `DailyReviewSummary` and says when a new one is due, which the app
/// decides itself.
public enum DailyReviewBuilder {
    /// Default cadence: 20 hours (not exactly 24h, so a user who opens the app
    /// at a slightly different time each day still gets a fresh digest daily).
    public static let defaultMinimumInterval: TimeInterval = 20 * 3600

    /// Whether it's time to generate a new digest. `lastGeneratedAt` nil (no
    /// digest ever generated) is always due.
    public static func isDue(lastGeneratedAt: Date?, now: Date, minimumInterval: TimeInterval = defaultMinimumInterval) -> Bool {
        guard let lastGeneratedAt else { return true }
        return now.timeIntervalSince(lastGeneratedAt) >= minimumInterval
    }

    /// The digest that `record` holds. Nil when a new one is due, also for one
    /// that does not say which checks did not run: it is of a version that
    /// counted other things under the same names.
    public static func current(_ record: DailyReviewRecord, now: Date) -> DailyReviewSummary? {
        guard !isDue(lastGeneratedAt: record.generatedAt, now: now), let summary = decode(record.summaryJSON),
              summary.checksNotRun != nil else { return nil }
        return summary
    }

    /// Counts the findings that are open. What a person answered or set aside is
    /// not told again.
    ///
    /// - Parameter queries: what the plans of the recent statements show, the
    ///   most severe first.
    public static func summarize(
        _ report: FindingsReport, queries: [Insight] = [], workloadSkipped: ProbeSkipReason? = nil
    ) -> DailyReviewSummary {
        let open = report.items.filter { $0.state == .open }.map(\.finding)
        var counts: [Int] = [], titles: [String] = []
        for (group, severity) in [(Finding.Group.stopsWork, Insight.Severity.critical), (.unanswered, .warning), (.tidy, .info)] {
            let found = open.filter { $0.check.known?.group == group }, planned = queries.filter { $0.severity == severity }
            counts.append(found.count + planned.count)
            titles += found.prefix(5).map { FindingWords.title($0, in: .english) } + planned.prefix(5).map(\.title)
        }
        let ran = Set(report.ran), withGap = Set(report.gaps.map(\.check)), checks = Finding.Check.Known.allCases.map { Finding.Check($0) }
        let withoutUse = Set(report.notForEngine + report.notAskedFor)
        return DailyReviewSummary(
            criticalCount: counts[0], warningCount: counts[1], infoCount: counts[2], topInsightTitles: Array(titles.prefix(5)),
            workloadSkipped: workloadSkipped, checksNotRun: checks.filter { !ran.contains($0) && !withoutUse.contains($0) },
            checksRunInPart: checks.filter { ran.contains($0) && withGap.contains($0) }, seesEverything: report.seesEverything,
            schemas: report.schemas
        )
    }

    public static func encode(_ summary: DailyReviewSummary) -> String {
        guard let data = try? JSONEncoder().encode(summary), let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    public static func decode(_ json: String) -> DailyReviewSummary? {
        try? JSONDecoder().decode(DailyReviewSummary.self, from: Data(json.utf8))
    }
}
