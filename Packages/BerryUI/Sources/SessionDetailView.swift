import BerryCore
import BerryDriverKit
import SwiftUI

/// The beginning of a statement in one line, and all of it under the pointer.
struct StatementLine: View {
    let text: String

    var body: some View {
        Text(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
            .font(.system(.callout, design: .monospaced))
            .lineLimit(1)
            .truncationMode(.tail)
            .help(text)
    }
}

/// Everything the server said about the selected session, and what can be
/// done to it.
struct SessionDetailView: View {
    let model: ProcessListModel
    let entry: SessionEntry
    /// Only the first lines, for a pane that has no room to scroll.
    var isFolded = false
    /// Too low a pane for the bar of progress beside what scrolls.
    @State private var isLow = false

    private var session: SessionSnapshot { entry.session }
    private var isEnded: Bool { model.ended != nil }
    private var status: SessionActionProgress? {
        if model.past != nil { return nil }
        return ProcessListText.status(of: session, isEnded: isEnded, model.progress[session.key])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isFolded ? BerryTheme.Space.xs : BerryTheme.Space.sm) {
            header.controlSize(isFolded ? .small : .regular)
            // The buttons above must not act on something out of sight.
            if !entry.statement.isEmpty {
                StatementLine(text: entry.statement)
            }
            if !isFolded {
                if !isLow { progress }
                ScrollView {
                    VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                        if isLow { progress }
                        facts
                        statement
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, isFolded ? BerryTheme.Space.sm : BerryTheme.Space.md)
        .padding(.vertical, isFolded ? BerryTheme.Space.xs : BerryTheme.Space.md)
        .background(BerryTheme.panel)
        .onGeometryChange(for: Bool.self) { $0.size.height < 205 } action: { isLow = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(session.operation == nil ? L("Details of session \(session.id.text)") : L("Details of operation \(session.id.text)"))
    }

    private var header: some View {
        WrappingBar(spacing: BerryTheme.Space.sm) {
            title.fixedSize()
            if model.showsPlans, !isEnded, !entry.isConcealed, session.state != .background {
                let isPossible = model.canShowPlan(of: session)
                Button(L("Show Plan")) { model.showPlan(of: session) }
                    .disabled(!isPossible)
                    .help(isPossible || !session.runsStatement
                        ? L("See how the server carries out the statement this session runs")
                        : L("Only statements such as SELECT, INSERT, UPDATE and DELETE have a plan."))
            }
            if let privilege = session.missingPrivilege, ProcessListText.canAct(on: session), !isEnded {
                Text(ProcessListText.missing(privilege)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let grant = model.grantStatement(for: privilege) {
                    CopyTextButton(title: L("Copy Statement for the Administrator"), text: grant)
                }
            } else if !isEnded, ProcessListText.canAct(on: session) {
                ForEach(model.actions, id: \.self) { button($0) }
            } else if !isEnded, session.operation?.isIndexBuild == true {
                Text(ProcessListModel.message(for: .indexBuild)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var title: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            let look = ProcessListText.look(of: session.state)
            Label {
                Text(status.map { ProcessListText.label(for: $0, of: session) } ?? SessionColumn.state.text(of: entry)).font(.headline)
            } icon: {
                Image(systemName: status.map(ProcessListText.symbol(of:)) ?? look.symbol)
                    .foregroundStyle(status == nil ? Color(nsColor: look.color) : .secondary)
            }
            Text(ProcessListText.name(of: session)).foregroundStyle(.secondary)
            if status == .sending { ProgressView().controlSize(.small) }
        }
    }

    private func button(_ action: SessionAction) -> some View {
        Button(ProcessListText.title(of: action, on: session), role: action == .endSession ? .destructive : nil) {
            Task { await model.send(action, to: session) }
        }
        .disabled(!model.canSend(action, to: session))
        .startsWrite()
    }

    @ViewBuilder
    private var progress: some View {
        if let progress = session.progress, !isEnded { bar(progress) }
    }

    private func bar(_ progress: ActivityProgress) -> some View {
        ProgressView(value: progress.fraction) {
            Text([progress.step, progress.fraction.formatted(.percent.precision(.fractionLength(0)))]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var facts: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .topLeading)], alignment: .leading, spacing: 6) {
            ForEach(ProcessListText.facts(of: entry), id: \.label) { fact in
                VStack(alignment: .leading, spacing: 1) {
                    Text(fact.label).font(.caption).foregroundStyle(.secondary)
                    Text(fact.value).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder
    private var statement: some View {
        if !entry.statement.isEmpty {
            HStack {
                Text(entry.runningFor == nil ? L("Last statement") : L("Statement")).font(.caption).foregroundStyle(.secondary)
                CopyTextButton(title: L("Copy"), text: entry.statement).buttonStyle(.borderless).controlSize(.small)
            }
            Text(entry.statement)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
