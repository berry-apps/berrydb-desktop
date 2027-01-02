import AppKit
import BerryCore
import SwiftUI

/// A query plan in the results pane: what it does in one sentence, where it
/// comes from, then its steps or the server's own rows.
struct PlanResultView: View {
    let plan: PlanResult
    let buffer: ResultBuffer
    private let failurePlace: ErrorExcerpt?
    private let goToFailure: (() -> Void)?
    private let failureNotes: [String]
    private let failedQuery: FailedQuery?
    /// Shows the rows as the server sent them instead of the steps.
    let showsOriginal: Bool
    let onStop: () -> Void
    /// Asks for the time limit and measures again; nil where there is nothing
    /// to measure again.
    let onChangeLimit: (() -> Void)?
    /// Called with the place of the selected step in the plan.
    let onSelect: (Int?) -> Void
    /// Where the assistant can be asked about it; nil for a plan that is not
    /// open in a tab.
    let asks: Asks?
    @Environment(WorkspaceViewModel.self) private var workspace: WorkspaceViewModel?
    /// What the user chose; nil leaves it to the width.
    @State private var showsDetails: Bool?
    @State private var selected: PlanOutline.Item?
    @State private var target: PlanOutlineView.Target?

    struct Asks: Equatable {
        let screen: AskScreen
        /// What a link to a step of it holds.
        let plan: UUID
    }

    init(
        plan: PlanResult, buffer: ResultBuffer, failurePlace: ErrorExcerpt? = nil, goToFailure: (() -> Void)? = nil,
        failureNotes: [String] = [], failedQuery: FailedQuery? = nil, showsOriginal: Bool, showsDetails: Bool? = nil,
        onStop: @escaping () -> Void = {}, onChangeLimit: (() -> Void)? = nil, onSelect: @escaping (Int?) -> Void = { _ in },
        asks: Asks? = nil
    ) {
        self.plan = plan
        self.buffer = buffer
        self.failurePlace = failurePlace
        self.goToFailure = goToFailure
        self.failureNotes = failureNotes
        self.failedQuery = failedQuery
        self.showsOriginal = showsOriginal
        self.onStop = onStop
        self.onChangeLimit = onChangeLimit
        self.onSelect = onSelect
        self.asks = asks
        _showsDetails = State(initialValue: showsDetails)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Whatever became of the plan.
            if let warning = plan.warning {
                MeasurementWarning(notice: warning)
                Divider()
            }
            if let notice = plan.substituteNotice {
                MeasurementWarning(notice: notice, symbol: "info.circle", color: .secondary)
                Divider()
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: workspace?.screenTarget, initial: true) { goToTarget() }
    }

    /// Goes to the step a link of an answer names. Every step of a plan that
    /// is on the screen is still there.
    private func goToTarget() {
        guard let asks, case .step(let plan, let step)? = workspace?.screenTarget?.item, plan == asks.plan else { return }
        target = .init(step: step, request: (target?.request ?? 0) + 1)
        workspace?.arrive(isThere: true)
    }

    private var notesOnFailure: [String] {
        var notes = failureNotes
        if plan.isRolledBack { notes.append(L("Its changes to rows were rolled back.")) }
        if plan.standsForWrite { notes.append(L("This is about the SELECT that finds the rows, not about the statement itself.")) }
        return notes
    }

    @ViewBuilder
    private var content: some View {
        switch buffer.state {
        case .running: PlanWaitingView(since: plan.requestedAt, work: plan.work, onStop: onStop)
        case .cancelled: stopped
        case .failed(let message):
            QueryErrorView(
                failure: buffer.failure ?? QueryFailure(message: message), place: failurePlace, goToPlace: goToFailure,
                title: plan.failureTitle(for: message),
                notes: notesOnFailure,
                query: failedQuery
            )
        case .complete:
            switch plan.reading {
            case nil: PlanWaitingView(since: plan.requestedAt, work: plan.work, onStop: onStop)
            case .notMeasured(let notice): MeasurementNoticeView(notice: notice, onChangeLimit: onChangeLimit)
            case .plan(let summary, let outline):
                GeometryReader { geometry in
                    // The table comes first; with less room its words are cut.
                    let showsDetails = self.showsDetails ?? (geometry.size.width >= 800)
                    VStack(alignment: .leading, spacing: 0) {
                        header(PlanSummaryText(summary, engine: plan.engineName), outline, showsDetails: showsDetails)
                        Divider()
                        if showsOriginal {
                            original
                        } else {
                            if outline.findings.hasNumbers {
                                PlanFindingsView(
                                    outline: outline, engine: plan.engineName, canBeMeasured: plan.canBeMeasured,
                                    limit: geometry.size.height * 0.4
                                ) { step in
                                    target = .init(step: step, request: (target?.request ?? 0) + 1)
                                }
                                .id(ObjectIdentifier(outline))
                                Divider()
                            }
                            // Another plan has other columns and selects a
                            // step of its own.
                            steps(outline, showsDetails: showsDetails, width: geometry.size.width)
                                .id(ObjectIdentifier(outline))
                        }
                    }
                }
            case .stopped: stopped
            case .noSteps: noSteps
            case .unreadable(let isTooLarge):
                VStack(alignment: .leading, spacing: 0) {
                    unreadableNotice(isTooLarge: isTooLarge)
                    Divider()
                    original
                }
            }
        }
    }

    private func select(_ item: PlanOutline.Item?) {
        selected = item
        onSelect(item?.step.id)
    }

    @ViewBuilder
    private func steps(_ outline: PlanOutline, showsDetails: Bool, width: CGFloat) -> some View {
        if outline.hasDetails {
            let basis = outline.basis ?? .cost
            let isNarrow = RowInspectorState.usesOverlay(width: width)
            let details = PlanStepDetails(item: selected, basis: basis, planAttributes: outline.attributes) { self.showsDetails = false }
            HSplitView {
                PlanOutlineView(outline: outline, engineName: plan.engineName, onSelect: { select($0) }, target: target)
                    .frame(minWidth: 160, maxWidth: .infinity, maxHeight: .infinity)
                if showsDetails && !isNarrow {
                    // A split view gives a new pane as much as it takes, so
                    // half of the room without this limit.
                    details.frame(minWidth: 240, maxWidth: max(240, width * 0.32))
                }
            }
            .overlay(alignment: .trailing) {
                if showsDetails && isNarrow {
                    details
                        .frame(width: min(300, width))
                        .background(.background)
                        .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 1) }
                }
            }
        } else {
            PlanOutlineView(outline: outline, engineName: plan.engineName, onSelect: { select($0) }, target: target)
        }
    }

    private func header(_ text: PlanSummaryText, _ outline: PlanOutline, showsDetails: Bool) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: text.headline)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: BerryTheme.Space.sm)
                if let asks { AskButton(screen: asks.screen).controlSize(.small) }
                if outline.hasDetails, !showsOriginal, !showsDetails {
                    Button(L("Show Details"), systemImage: "sidebar.trailing") { self.showsDetails = true }
                        .controlSize(.small)
                }
            }
            if !text.notes.isEmpty {
                Text(verbatim: text.notes.joined(separator: " "))
                    .font(.callout)
            }
            if let advice = text.advice {
                Text(verbatim: advice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let note = plan.valuesNote {
                Text(verbatim: note)
                    .font(.callout)
            }
            source(mark: outline.isMeasured ? .measured : .estimated, plan.kind ?? outline.kind, cost: outline.costText)
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(PlanHeaderPadding())
    }

    private func unreadableNotice(isTooLarge: Bool) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(isTooLarge
                ? L("This plan is too large to show as steps, so it is shown in its original form.")
                : L("BerryDB could not read this plan, so it is shown in its original form."))
                .fixedSize(horizontal: false, vertical: true)
            source(mark: .notChecked, L("Not checked"))
        }
        .modifier(PlanHeaderPadding())
    }

    /// Where the plan comes from. The statement and the time are in the help
    /// text, since they matter only once there is doubt.
    private func source(mark: EvidenceMark, _ kind: String, cost: String? = nil) -> some View {
        HStack(spacing: 0) {
            EvidenceLabel(mark: mark, text: kind)
            if let cost { Text(verbatim: " · " + cost) }
            Text(verbatim: " · \(plan.engineName) · \(plan.connectionName)").lineLimit(1).truncationMode(.middle)
            ForEach(plan.differencesFromRun, id: \.self) {
                Text(verbatim: " · " + $0).lineLimit(1).layoutPriority(1)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(plan.help)
    }

    private var stopped: some View {
        ContentUnavailableView(L("Stopped before the plan was ready."), systemImage: "stop.circle")
    }

    private var noSteps: some View {
        ContentUnavailableView(
            L("\(plan.engineName) reports no steps for this statement."), systemImage: "list.bullet.indent",
            // `DELETE FROM t` without a condition gives no step on SQLite and
            // empties the table. PostgreSQL answers with an empty list for a
            // statement that a rule takes away.
            description: Text(buffer.planDocument.map(PlanResult.isEmptyList) == true
                ? L("A rule of the table replaces it with nothing, so running it does nothing.")
                : L("That does not mean the statement does little: it can still write or delete rows."))
        )
    }

    /// The numbers are only there to tell which step belongs to which.
    private static let widths: [String: CGFloat] = ["id": 52, "parent": 60, "notused": 64]

    @ViewBuilder
    private var original: some View {
        if let document = buffer.planDocument {
            PlanDocumentView(text: document)
        } else {
            grid
        }
    }

    private var grid: some View {
        var grid = DataGridView(
            buffer: buffer, isEditable: false, copyFormats: [.csv, .json, .markdown, .html],
            onCopy: { rows, format in
                GridCopy.copy(format: format, buffer: buffer, rowIndexes: rows, tableRef: nil, dialect: nil)
            }
        )
        grid.columnWidths = Self.widths
        // Two plans of one engine can have the same columns and as many rows.
        return grid.id(ObjectIdentifier(buffer))
    }
}

private struct PlanHeaderPadding: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, BerryTheme.Space.md)
            .padding(.vertical, BerryTheme.Space.sm + 2)
    }
}

/// Shown from the second on, so that a plan that comes at once does not
/// flash a message first.
struct PlanWaitingView: View {
    let since: Date
    let work: PlanResult.Work
    let onStop: () -> Void

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = Int(context.date.timeIntervalSince(since))
            if seconds >= 1 {
                VStack(spacing: BerryTheme.Space.md) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: text(Self.text(seconds)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if work == .undoing(isWrite: true) {
                        Text(L("This can take as long as the statement itself ran. The rows stay locked until then."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    Button(isUndoing ? L("Stop Waiting") : L("Stop"), action: onStop)
                }
                .padding(.horizontal, BerryTheme.Space.md)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isUndoing: Bool { if case .undoing = work { true } else { false } }

    private func text(_ time: String) -> String {
        switch work {
        case .planning: L("Waiting for the plan… \(time)")
        case .measuring: L("Running and measuring… \(time)")
        case .undoing(let isWrite): isWrite ? L("Undoing the changes… \(time)") : L("Ending the statement… \(time)")
        }
    }

    private static func text(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

extension PlanResult {
    static func isEmptyList(_ document: String) -> Bool { document.filter { !$0.isWhitespace } == "[]" }

    /// The statement and when its plan was asked for.
    var help: String {
        let limit = 600
        let shown = statement.count > limit ? statement.prefix(limit) + "…" : statement
        // A plan of an earlier day is shown as well.
        let isToday = Calendar.current.isDateInToday(requestedAt)
        let time = requestedAt.formatted(date: isToday ? .omitted : .abbreviated, time: .standard)
        let place = [kept?.database, kept?.serverVersion].compactMap(\.self).joined(separator: " · ")
        return "\(shown)\n" + L("Requested at \(time)") + (place.isEmpty ? "" : "\n" + place)
    }
}

/// A document of the server as it came, to read, search and copy.
struct PlanDocumentView: NSViewRepresentable {
    let text: String
    var label = L("Original")

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let view = scrollView.documentView as? NSTextView else { return scrollView }
        view.isEditable = false
        view.isRichText = false
        view.usesFindBar = true
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.layoutManager?.allowsNonContiguousLayout = true
        view.setAccessibilityLabel(label)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let lines = Self.lines(of: text)
        guard let view = scrollView.documentView as? NSTextView, view.string != lines else { return }
        view.string = lines
    }

    /// SQL Server sends its document as one line, which takes seconds to lay
    /// out when it is long.
    static func lines(of document: String) -> String {
        document.first == "<" ? document.replacingOccurrences(of: "><", with: ">\n<") : document
    }
}
