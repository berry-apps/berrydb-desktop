import BerryGraph
import BerryStore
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
    let onReveal: (SchemaObjectKey) -> Void
    /// Hears of everything the panel shows, so that it can be read while the
    /// panel is not in sight.
    var onShow: (ToolScreens.Insights) -> Void = { _ in }
    let onOpenSQL: (String) -> Void
 /// Records that the user applied/dismissed an insight — id is
    /// `Insight.id`, stable across refreshes so repeat feedback accumulates.
    let onApply: (String) -> Void
    let onDismissInsight: (String) -> Void
    /// The finding a link of an answer leads to, and whom to tell whether it
    /// is there.
    var target: ScreenTarget?
    var onArrive: (Bool) -> Void = { _ in }
    let onClose: () -> Void

    @State private var shown = ToolScreens.Insights()
    @State private var summary: DailyReviewSummary?
    /// The finding to scroll to.
    @State private var arrived: String?

    private var insights: [Insight] { shown.list }
    private var isLoading: Bool { shown.isLoading }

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
                AskButton(screen: .insights, isEmpty: insights.isEmpty)
                Button(L("Close")) { onClose() }
            }
            .padding()
            Divider()
            StoredSchemaFrame(panel: schema, isEmpty: insights.isEmpty && !isLoading) { content }
        }
        .task(id: schema.status.revision) { await refresh() }
        .onChange(of: shown, initial: true) { _, shown in onShow(shown) }
        .onChange(of: target, initial: true) { goToTarget() }
        .onChange(of: isLoading) { goToTarget() }
    }

    /// Selects the finding once the list is there.
    private func goToTarget() {
        guard case .finding(let place)? = target?.item, !isLoading else { return }
        let isThere = insights.contains { $0.place == place }
        if isThere {
            shown.selectedPlace = place
            arrived = place
        }
        onArrive(isThere)
    }

 /// Database Architecture Score — computed live from
    /// the same `insights` this panel already loaded, not a separate fetch.
    /// Deliberately just Overall/Schema/Index/Performance: those are the only
    /// categories with any real analyzer behind them (see
    /// `ArchitectureScoreCalculator`'s doc comment for why Security/Storage/
    /// Maintainability aren't fabricated as separate numbers).
    private var architectureScoreBadge: some View {
        let score = ArchitectureScoreCalculator.score(insights)
        return Text(verbatim: "\(score.overall)/100")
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
        shown.isLoading = true
        let report = await load()
        shown.list = report.insights
        shown.workloadSkipped = report.workloadSkipped
        shown.isLoading = false
        summary = dailyReview()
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
                Text(verbatim: "• \(title)").font(.caption).foregroundStyle(.secondary)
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
        Label(count.formatted(), systemImage: icon(severity))
            .font(.callout.weight(.medium))
            .foregroundStyle(color(severity))
            .accessibilityLabel(sectionTitle(severity, count: count))
    }

    /// What is said before the findings. It scrolls with them, since a low
    /// pane has no room for both.
    @ViewBuilder private var notes: some View {
        if let summary { dailyReviewSection(summary) }
        if let workloadSkipped = shown.workloadSkipped {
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
            ScrollViewReader { proxy in
                List(selection: $shown.selectedPlace) {
                    notes
                    ForEach(order, id: \.self) { severity in
                        let group = insights.filter { $0.severity == severity }
                        if !group.isEmpty {
                            Section(sectionTitle(severity, count: group.count)) {
                                ForEach(group, id: \.place) { row($0) }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .onChange(of: arrived, initial: true) { _, place in
                    guard let place else { return }
                    proxy.scrollTo(place)
                    arrived = nil
                }
            }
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
                if let table = insight.target {
                    Button {
                        onReveal(table)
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
                    shown.list.removeAll { $0.id == insight.id }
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
