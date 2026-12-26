import BerryGraph
import SwiftUI

/// Insight Panel: shows the offline analyzers'
/// findings grouped by severity. Each finding can reveal its table in the
/// sidebar, and — when it carries a `suggestedSQL` — open that fix in a new
/// editor tab, where it still goes through preview + DangerGuard. Nothing
/// runs automatically.
struct InsightPanelView: View {
    /// The stored schema; the findings load again when its revision moves.
    let schema: StoredSchemaPanel
    let load: () async -> InsightsReport
 /// Yesterday's-to-today digest — a stale snapshot (up to
    /// ~20h old) computed once per day from the same analyzers as `load`,
    /// nil until the first one has been generated for this profile.
    let dailyReview: () -> DailyReviewSummary?
    let onReveal: (String) -> Void
    let onOpenSQL: (String) -> Void
 /// Records that the user applied/dismissed an insight — id is
    /// `Insight.id`, stable across refreshes so repeat feedback accumulates.
    let onApply: (String) -> Void
    let onDismissInsight: (String) -> Void
    let onClose: () -> Void

    @State private var insights: [Insight] = []
    @State private var workloadSkipped: ProbeSkipReason?
    @State private var summary: DailyReviewSummary?
    @State private var isLoading = false

    private let order: [Insight.Severity] = [.critical, .warning, .info]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("Database Insights")).font(.headline)
                if !insights.isEmpty { architectureScoreBadge }
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
                Button { Task { await refresh() } } label: {
                    Label(L("Refresh"), systemImage: "arrow.clockwise")
                }
                .disabled(isLoading || !schema.status.hasCopy)
                Button(L("Close")) { onClose() }
            }
            .padding()
            Divider()
            StoredSchemaFrame(panel: schema, isEmpty: insights.isEmpty && !isLoading) { content }
        }
        .task(id: schema.status.revision) { await refresh() }
    }

 /// Database Architecture Score — computed live from
    /// the same `insights` this panel already loaded, not a separate fetch.
    /// Deliberately just Overall/Schema/Index/Performance: those are the only
    /// categories with any real analyzer behind them (see
    /// `ArchitectureScoreCalculator`'s doc comment for why Security/Storage/
    /// Maintainability aren't fabricated as separate numbers).
    private var architectureScoreBadge: some View {
        let score = ArchitectureScoreCalculator.score(insights)
        return Text("\(score.overall)/100")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(scoreColor(score.overall))
            .help(architectureScoreHelp(score))
    }

    private func scoreColor(_ value: Int) -> Color {
        switch value {
        case 90...: .green
        case 70..<90: .yellow
        default: .red
        }
    }

    private func architectureScoreHelp(_ score: ArchitectureScore) -> String {
        "\(L("Schema")): \(score.schema)/100 · \(L("Index")): \(score.index)/100 · \(L("Performance")): \(score.performance)/100"
    }

    private func refresh() async {
        isLoading = true
        let report = await load()
        insights = report.insights
        workloadSkipped = report.workloadSkipped
        summary = dailyReview()
        isLoading = false
    }

 /// today's health snapshot — same severities as the list below,
    /// just pre-bucketed as of the last time it was generated.
    private func dailyReviewSection(_ summary: DailyReviewSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Today's Summary")).font(.subheadline.weight(.semibold))
            HStack(spacing: 16) {
                countBadge(summary.criticalCount, severity: .critical)
                countBadge(summary.warningCount, severity: .warning)
                countBadge(summary.infoCount, severity: .info)
            }
            ForEach(summary.topInsightTitles, id: \.self) { title in
                Text("• \(title)").font(.caption).foregroundStyle(.secondary)
            }
            if let reason = summary.workloadSkipped {
                Text(workloadNotAnalyzed(reason)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func workloadNotAnalyzed(_ reason: ProbeSkipReason) -> String {
        let why = switch reason {
        case .noProfile: L("the connection is not a saved profile")
        case .production: L("the connection is labelled production")
        case .planUnsupported: L("EXPLAIN is not available for this connection")
        case .engineDeferred: L("plans of this database are not analyzed yet")
        case .sessionHoldsHiddenState: L("a transaction or session setting is open on the connection")
        case .sideConnectionUnavailable: L("no separate connection is available for query plans")
        }
        return L("Workload not analyzed: \(why)")
    }

    private func countBadge(_ count: Int, severity: Insight.Severity) -> some View {
        Label("\(count)", systemImage: icon(severity))
            .font(.callout.weight(.medium))
            .foregroundStyle(color(severity))
            .accessibilityLabel(sectionTitle(severity, count: count))
    }

    /// What is said before the findings. It scrolls with them, since a low
    /// pane has no room for both.
    @ViewBuilder private var notes: some View {
        if let summary { dailyReviewSection(summary) }
        if let workloadSkipped {
            Text(workloadNotAnalyzed(workloadSkipped)).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var content: some View {
        if insights.isEmpty {
            VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
                notes
                ContentUnavailableView(
                    L("No insights"),
                    systemImage: isLoading ? "hourglass" : "checkmark.seal",
                    description: Text(isLoading
                        ? L("Analyzing schema and recent queries…")
                        : L("Nothing in the schema or in recent queries needs attention."))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding()
            .scrollsWhereLow()
        } else {
            List {
                notes
                ForEach(order, id: \.self) { severity in
                    let group = insights.filter { $0.severity == severity }
                    if !group.isEmpty {
                        Section(sectionTitle(severity, count: group.count)) {
                            ForEach(group) { row($0) }
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private func row(_ insight: Insight) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon(insight.severity)).accessibilityHidden(true).foregroundStyle(color(insight.severity))
                Text(insight.title).font(.body.weight(.semibold))
            }
            Text(insight.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                if let name = insight.targetName {
                    Button {
                        onReveal(name)
                    } label: {
                        Label(L("Reveal"), systemImage: "arrow.right.circle")
                    }
                }
                if let sql = insight.suggestedSQL {
                    Button {
                        onApply(insight.id)
                        onOpenSQL(sql)
                    } label: {
                        Label(L("Open Fix in Editor"), systemImage: "curlybraces.square")
                    }
                }
                Spacer()
                Button {
                    onDismissInsight(insight.id)
                    insights.removeAll { $0.id == insight.id }
                } label: {
                    Label(L("Dismiss"), systemImage: "xmark.circle")
                }
                .help(L("Don't show this again"))
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .padding(.vertical, 4)
    }

    private func sectionTitle(_ severity: Insight.Severity, count: Int) -> String {
        let name = switch severity {
        case .critical: L("Critical")
        case .warning: L("Warnings")
        case .info: L("Suggestions")
        }
        return "\(name) (\(count))"
    }

    private func icon(_ severity: Insight.Severity) -> String {
        switch severity {
        case .critical: "exclamationmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "lightbulb"
        }
    }

    private func color(_ severity: Insight.Severity) -> Color {
        switch severity {
        case .critical: .red
        case .warning: .orange
        case .info: .blue
        }
    }
}
