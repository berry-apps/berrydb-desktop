import BerryCore
import BerryDriverKit
import Foundation

/// What one harvest produced, and why it stopped sending probes if it did.
public struct PlanHarvestResult: Sendable {
    public let insights: [Insight]
    /// Set when the policy refused a probe or no connection could be had to
    /// send one on, before the first probe or part way through; the insights
    /// then cover only the statements probed before.
    public let skipped: ProbeSkipReason?
    /// The statements that a plan was wanted for, and those whose plan was
    /// read. No insight says something only about the latter.
    public let queries: Int, queriesRead: Int

    public init(insights: [Insight], skipped: ProbeSkipReason?, queries: Int, queriesRead: Int) {
        self.insights = insights
        self.skipped = skipped
        self.queries = queries
        self.queriesRead = queriesRead
    }
}

/// Harvests execution plans for the recent workload
/// For each distinct recent SELECT it asks for the estimated plan — which
/// estimates the plan WITHOUT executing the query, so no user rows are read
/// — parses the plan, and feeds the Query Analyzer.
///
/// Best-effort: statements that fail to plan (stale schema, dialect quirks) are
/// skipped. The plans are made through `PlanRouter`, on a connection other
/// than the user's, and none of them enters the query history.
public enum PlanHarvester {
    /// Analyze up to `limit` distinct recent SELECTs from the workload.
    ///
    /// `shouldProbe` is asked before every probe, not once, because the user
    /// can open a transaction while the harvest runs, whose changes the plans
    /// would not take into account.
    ///
    /// Takes the router and not a way to make plans, so that no caller can
    /// have them made on the session's own connection. The harvest ends when
    /// the router has no other connection to give: each further try could be
    /// another login.
    ///
    /// A session whose driver has no EXPLAIN, or whose plans cannot be read
    /// here, sends nothing, whatever `shouldProbe` answers.
    public static func analyze(
        statements: [String], session: Session, through router: PlanRouter, limit: Int = 30,
        shouldProbe: @Sendable () async -> ProbeDecision
    ) async -> PlanHarvestResult {
        let candidates = candidates(statements, dialect: session.dialect, limit: limit)
        var analyzed: [AnalyzedQuery] = []
        var skipped: ProbeSkipReason?
        func result() -> PlanHarvestResult {
            PlanHarvestResult(
                insights: QueryPlanAnalyzer.analyze(analyzed), skipped: skipped, queries: candidates.count, queriesRead: analyzed.count
            )
        }
        guard !candidates.isEmpty else { return result() }
        guard session.capabilities.explain else {
            skipped = .planUnsupported
            return result()
        }
        guard PlanProbePolicy.canRead(plansOf: session.config.driver) else {
            skipped = .engineDeferred
            return result()
        }
        for sql in candidates {
            if case let .skip(reason) = await shouldProbe() {
                skipped = reason
                break
            }
            switch await probe(sql, session: session, through: router) {
            case .plan(let plan): analyzed.append(AnalyzedQuery(sql: sql, plan: plan))
            case .noPlan: continue
            case .noFurtherPlans(let reason): skipped = reason
            }
            if skipped != nil { break }
        }
        return result()
    }

    // MARK: - Candidate selection

    /// Distinct, EXPLAIN-able SELECTs — skips non-SELECTs, already-EXPLAIN'd
    /// statements, and what the app itself sent.
    static func candidates(_ statements: [String], dialect: any SQLDialect, limit: Int) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in statements {
            let sql = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = sql.lowercased()
            guard lower.hasPrefix("select"), !lower.hasPrefix("explain") else { continue }
            guard !isProbe(lower), !isKillStatement(lower, dialect: dialect) else { continue }
            guard seen.insert(normalize(lower)).inserted else { continue }
            result.append(sql)
            if result.count >= limit { break }
        }
        return result
    }

    /// The harvester's own metadata reads (stats/catalog) — never worth planning.
    private static func isProbe(_ lower: String) -> Bool {
        lower.contains("pg_stat") || lower.contains("pg_catalog")
            || lower.contains("information_schema") || lower.contains("sqlite_master")
    }

    /// Whether this is what the Processes view sends to end a server session,
    /// which older versions recorded in the history.
    private static func isKillStatement(_ lower: String, dialect: any SQLDialect) -> Bool {
        let numbers = lower.split(whereSeparator: { !($0.isASCII && $0.isNumber) })
        guard numbers.count == 1, let kill = dialect.killSessionSQL(id: String(numbers[0])) else { return false }
        return normalize(kill.lowercased()) == normalize(lower)
    }

    /// Collapse whitespace so trivially-different spellings dedupe to one probe.
    private static func normalize(_ lower: String) -> String {
        lower.split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline })
            .joined(separator: " ")
    }

    // MARK: - EXPLAIN

    private enum Probe {
        case plan(QueryPlan)
        /// This statement cannot be planned; the next one may be.
        case noPlan
        case noFurtherPlans(ProbeSkipReason)
    }

    private static func probe(_ sql: String, session: Session, through router: PlanRouter) async -> Probe {
        let plan: RawPlan
        do {
            let steps = try QueryService.planSteps(for: sql, on: session)
            plan = try await router.captureInBackground(steps, on: session)
        } catch SidePlanRefused.sessionState {
            return .noFurtherPlans(.sessionHoldsHiddenState)
        } catch SidePlanRefused.noConnection {
            return .noFurtherPlans(.sideConnectionUnavailable)
        } catch is CancellationError {
            // The session was closed, or whoever waits for the harvest left.
            // `DriverError.cancelled` is another matter: it also stands for a
            // plan that took too long.
            return .noFurtherPlans(.sideConnectionUnavailable)
        } catch {
            return .noPlan
        }
        let names = plan.columns.map(\.name)
        let rows = plan.rows.map { row in
            Dictionary(
                zip(names, row).compactMap { name, value in value.displayString.map { (name, $0) } },
                uniquingKeysWith: { $1 }
            )
        }
        guard !rows.isEmpty else { return .noPlan }
        return .plan(QueryPlanParser.parse(rows: rows, dialect: session.config.driver))
    }
}
